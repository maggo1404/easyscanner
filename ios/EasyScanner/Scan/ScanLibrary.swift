import Foundation

/// What the app has captured, for the on-phone viewer: the scan sessions
/// (`Documents/sessions/<id>/`: photos, scan.ply / laser.ply) and the loose
/// expert-mode exports (the PLY files in `Documents/scans/`), newest first.
enum ScanLibrary {
    struct Item: Identifiable, Hashable {
        /// The session id (`yyyyMMdd-HHmmss`) or the export's file name without `.ply`.
        let name: String
        /// When it was taken, read from that name (the newest file's time when the name says nothing).
        let captured: Date
        /// The session's folder, nil for an export.
        let dir: URL?
        let cloud: URL?
        let points: Int?
        let photos: [URL]
        /// A session that was saved (finished), and so is complete.
        let saved: Bool
        /// The size of what deleting the item removes, its captures included.
        let bytes: Int64

        var id: String { root?.plainPath ?? name }
        var isSession: Bool { dir != nil }
        /// What the item is on disk: deleting it removes this (and a session's captures).
        var root: URL? { dir ?? cloud }
    }

    struct LibraryError: Error, LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// Walks the folders: off the main thread.
    static func list(files: URL = AppFiles.documents, zone: TimeZone = .current) -> [Item] {
        let sessions = files.appending(path: "sessions").entries
            .filter { $0.isFolder }
            .compactMap { session($0, zone: zone) }
        let scans = files.appending(path: "scans").entries
            .filter { $0.isFile && $0.lastPathComponent.hasSuffix(".ply") }
            .map { export($0, zone: zone) }
        return (sessions + scans).sorted { $0.captured > $1.captured }
    }

    /// A session folder as an item; nil when it holds no file of its own
    /// (dot-files aside). A folder with neither a cloud nor a photo is still
    /// listed, so the library can delete it.
    static func session(_ dir: URL, zone: TimeZone = .current) -> Item? {
        let cloud = cloudOf(dir)
        let photos = SessionStore.photos(dir)
        let files = allFiles(dir)
        if cloud == nil, photos.isEmpty, files.allSatisfy({ $0.lastPathComponent.hasPrefix(".") }) { return nil }
        let name = dir.lastPathComponent
        var bytes = files.reduce(Int64(0)) { $0 + $1.fileSize }
        for capture in CaptureFiles.of(session: dir) {
            bytes += allFiles(capture).reduce(Int64(0)) { $0 + $1.fileSize }
        }
        return Item(
            name: name,
            captured: capturedAt(name, zone: zone) ?? newest(files, else: dir),
            dir: dir,
            cloud: cloud,
            points: cloud.flatMap { plyVertexCount($0) },
            photos: photos,
            saved: SessionStore.isSaved(dir),
            bytes: bytes)
    }

    /// An expert-mode export (a loose PLY).
    static func export(_ ply: URL, zone: TimeZone = .current) -> Item {
        var name = ply.lastPathComponent
        if name.hasSuffix(".ply") { name.removeLast(4) }
        return Item(
            name: name,
            captured: capturedAt(name, zone: zone) ?? modified(ply),
            dir: nil,
            cloud: ply,
            points: plyVertexCount(ply),
            photos: [],
            saved: true,
            bytes: ply.fileSize)
    }

    /// The local time a capture was named after: sessions are `yyyyMMdd-HHmmss`,
    /// expert-mode exports `scan_yyyyMMdd_HHmmss`; nil
    /// for any other name.
    static func capturedAt(_ name: String, zone: TimeZone = .current) -> Date? {
        guard let match = name.range(of: "(^|_)[0-9]{8}[-_][0-9]{6}$", options: .regularExpression) else { return nil }
        var stamp = String(name[match])
        if stamp.hasPrefix("_") { stamp.removeFirst() }
        stamp = stamp.replacingOccurrences(of: "_", with: "-")
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone
        f.isLenient = false
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.date(from: stamp)
    }

    /// The Z-up scan.ply when the session has one, else its laser.ply (board-centred, also Z up).
    static func cloudOf(_ dir: URL) -> URL? {
        [SessionStore.scanPly, SessionStore.laserPly]
            .map { dir.appending(path: $0) }
            .first { $0.isFile && $0.fileSize > 0 }
    }

    /// The vertex count from a PLY's header alone, or nil when it is not a PLY.
    static func plyVertexCount(_ file: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        guard let data = try? h.read(upToCount: 4096), let text = String(data: data, encoding: .isoLatin1), text.hasPrefix("ply") else { return nil }
        let head = text.components(separatedBy: "end_header").first ?? text
        for line in head.split(whereSeparator: \.isNewline) where line.hasPrefix("element vertex ") {
            return Int(line.dropFirst("element vertex ".count).trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func allFiles(_ dir: URL) -> [URL] {
        var out: [URL] = []
        for f in dir.entries {
            if f.isFolder { out += allFiles(f) } else { out.append(f) }
        }
        return out
    }

    private static func modified(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
    }

    /// When the scan last changed; dot-files next to it are not the scan.
    private static func newest(_ files: [URL], else dir: URL) -> Date {
        files.filter { !$0.lastPathComponent.hasPrefix(".") }.map { modified($0) }.max() ?? modified(dir)
    }

    // MARK: What a card says

    /// "12,345 pts · 7 photos", or what is missing.
    static func metaText(_ item: Item) -> String {
        var parts: [String] = []
        if item.cloud == nil {
            parts.append(String(localized: "no cloud"))
        } else if let points = item.points {
            parts.append(String(localized: "\(points.formatted()) pts"))
        } else {
            parts.append(String(localized: "cloud"))
        }
        if !item.photos.isEmpty { parts.append(photosText(item.photos.count)) }
        return parts.joined(separator: " · ")
    }

    static func photosText(_ count: Int) -> String {
        count == 1 ? String(localized: "1 photo") : String(localized: "\(count) photos")
    }

    static func sizeText(_ item: Item) -> String {
        ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
    }

    static func dateText(_ item: Item) -> String {
        item.captured.formatted(date: .abbreviated, time: .shortened)
    }

    /// The body of the question before a delete.
    static func deleteMessage(_ item: Item) -> String {
        let what: String
        if item.isSession {
            let photos = item.photos.isEmpty ? String(localized: "no photos") : photosText(item.photos.count)
            what = String(localized: "the whole session folder (\(photos))")
        } else {
            what = String(localized: "the PLY file")
        }
        return String(localized: "\(item.name): \(what) will be deleted from the \(DeviceName.current). Nothing of it will be left unless you shared or copied it.")
    }

    // MARK: Delete and share

    /// The session folder with its captures, or the export file, for good.
    /// A session the scan screen still has open is refused. Blocking.
    static func delete(_ item: Item) throws {
        if let dir = item.dir {
            if OpenSessions.isOpen(dir.lastPathComponent) {
                throw LibraryError(text: String(localized: "A scan is still open on this \(DeviceName.current). Finish or discard it first."))
            }
            if !SessionStore.delete(dir) {
                throw LibraryError(text: String(localized: "Could not delete all of \(item.name)"))
            }
        } else if let cloud = item.cloud {
            do {
                try FileManager.default.removeItem(at: cloud)
            } catch {
                throw LibraryError(text: String(localized: "Could not delete all of \(item.name)"))
            }
        }
    }

    /// The item's PLY for the share sheet.
    static func plyURL(_ item: Item) throws -> URL {
        guard let cloud = item.cloud else { throw LibraryError(text: String(localized: "this scan has no cloud")) }
        return cloud
    }

    /// What to hand the share sheet for the whole item: a session as one zip
    /// (photos, clouds, captures), an export as its PLY. Blocking.
    static func shareURL(_ item: Item) throws -> URL {
        if let dir = item.dir { return try SessionStore.zip(dir) }
        return try plyURL(item)
    }
}
