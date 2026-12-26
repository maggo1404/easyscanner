import SwiftUI
import UIKit

/// The pictures of the library's rows: the cloud drawn from above and aside,
/// or the first photo for a scan without one. Kept in memory once made.
enum ScanThumbnails {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 32 << 20
        return c
    }()

    /// Enough dots for a picture this small.
    private static let maxPoints = 60_000

    static func image(for item: ScanLibrary.Item, size: CGSize, scale: CGFloat, dark: Bool, displayDegrees: Int) async -> UIImage? {
        let changed = item.cloud.flatMap { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
        let key = "\(item.id)|\(changed?.timeIntervalSince1970 ?? 0)|\(item.photos.count)|\(size.width)x\(size.height)@\(scale)|\(dark)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        var made: UIImage?
        if let url = item.cloud {
            let cloud = await Task.detached(priority: .utility) { try? PlyCloud.read(url, maxPoints: maxPoints) }.value
            if let cloud, cloud.count > 0 {
                made = await thumbnail(of: cloud, size: size, scale: scale, dark: dark)
            }
        }
        if made == nil, let dir = item.dir, let first = item.photos.first {
            let px = Int(max(size.width, size.height) * scale)
            made = await Task.detached(priority: .utility) {
                let turn = SessionPhotos.orientation(dir: dir, photos: [first], displayDegrees: displayDegrees).degrees(first)
                return SessionPhotos.image(first, maxPx: px, degrees: turn)
            }.value
        }
        if let made {
            let cost = Int(made.size.width * made.scale * made.size.height * made.scale) * 4
            cache.setObject(made, forKey: key, cost: cost)
        }
        return made
    }

    /// The screen's turn in the sense `SessionPhotos` uses, for photos without a pose.
    @MainActor static func displayDegrees() -> Int {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let angle = PreviewGeometry.angle(for: scene?.effectiveGeometry.interfaceOrientation ?? .portrait)
        return PreviewGeometry.normalized(90 - angle)
    }
}

/// A row's picture; decorative, the row's text says what the scan is.
struct ScanThumbnail: View {
    let item: ScanLibrary.Item
    @Environment(\.colorScheme) var scheme
    @Environment(\.displayScale) var scale
    @State var picture: UIImage?
    @State var loading = true

    private static let size = CGSize(width: 96, height: 72)

    var body: some View {
        ZStack {
            Theme.canvas
            if let picture {
                Image(uiImage: picture)
                    .resizable()
                    .scaledToFill()
            } else if loading {
                ProgressView()
            } else {
                Image(systemName: item.cloud == nil ? "photo" : "cube")
                    .font(.title2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
        .accessibilityHidden(true)
        .task(id: "\(item.id)|\(item.bytes)|\(scheme == .dark)") {
            picture = await ScanThumbnails.image(for: item, size: Self.size, scale: scale, dark: scheme == .dark,
                                                 displayDegrees: ScanThumbnails.displayDegrees())
            loading = false
        }
    }
}
