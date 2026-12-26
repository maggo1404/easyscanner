import CryptoKit
import Foundation

/// Where the app keeps things. Everything a user may want stands in
/// Documents, which the Files app shows; the calibration stands apart.
enum AppFiles {
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    /// The engine's folder: live_intrinsics.json, laser_plane.json, imu_calib.json.
    static let engine = made(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "engine", directoryHint: .isDirectory))
    static let sessions = made(documents.appending(path: "sessions", directoryHint: .isDirectory))
    static let scans = made(documents.appending(path: "scans", directoryHint: .isDirectory))
    static let captures = documents.appending(path: "captures", directoryHint: .isDirectory)
    static let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    static let hostedStore = caches.appending(path: "hosted-shots", directoryHint: .isDirectory)
    static let recordings = documents.appending(path: "recordings", directoryHint: .isDirectory)

    static func made(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func freeBytes(_ url: URL = documents) -> Int64 {
        (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
    }

    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
}

extension URL {
    var isFile: Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path(percentEncoded: false), isDirectory: &dir) && !dir.boolValue
    }

    var isFolder: Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path(percentEncoded: false), isDirectory: &dir) && dir.boolValue
    }

    var exists: Bool { FileManager.default.fileExists(atPath: path(percentEncoded: false)) }
    var plainPath: String { path(percentEncoded: false) }
    var fileSize: Int64 { Int64((try? resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }

    /// The entries of a folder, hidden ones too, by name.
    var entries: [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: self, includingPropertiesForKeys: nil)) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func delete() { try? FileManager.default.removeItem(at: self) }

    func readJSON() -> JSON? {
        guard let d = try? Data(contentsOf: self) else { return nil }
        return try? JSON.parse(d)
    }
}

func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    var s = ""
    for b in bytes { s += String(format: "%02x", b) }
    return s
}

func sha256Hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

func sha256Hex(file: URL) throws -> String {
    let h = try FileHandle(forReadingFrom: file)
    defer { try? h.close() }
    var sha = SHA256()
    while let d = try h.read(upToCount: 1 << 20), !d.isEmpty { sha.update(data: d) }
    return hex(sha.finalize())
}

func utcText(_ d: Date = Date()) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")
    f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    return f.string(from: d)
}

func localStamp(_ d: Date = Date(), _ format: String = "yyyyMMdd-HHmmss") -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = format
    return f.string(from: d)
}

/// Number formatting without the user's locale, for files and protocols.
func fmt(_ format: String, _ args: CVarArg...) -> String {
    String(format: format, locale: Locale(identifier: "en_US_POSIX"), arguments: args)
}
