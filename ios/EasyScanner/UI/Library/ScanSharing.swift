import Observation
import SwiftUI

/// Prepares what the share sheet gets (a PLY, or a session as one ZIP) off the
/// main thread; `scanSharing(_:)` shows the progress, the sheet and errors.
@MainActor @Observable final class ScanSharer {
    struct File: Identifiable {
        let id = UUID()
        let url: URL
    }

    private(set) var preparing = false
    var file: File?
    var failure: String?

    /// `everything`: the whole item (a session's ZIP), else the point cloud alone.
    func share(_ item: ScanLibrary.Item, everything: Bool) {
        guard !preparing else { return }
        preparing = true
        AccessibilityNotification.Announcement(String(localized: "Preparing to share")).post()
        Task {
            let made = await Task.detached(priority: .userInitiated) {
                Result<URL, Error> {
                    if everything { return try ScanLibrary.shareURL(item) }
                    return try ScanSharer.namedCloud(item)
                }
            }.value
            preparing = false
            switch made {
            case .success(let url): file = File(url: url)
            case .failure(let error): failure = error.localizedDescription
            }
        }
    }

    /// The cloud under the scan's own name: every session calls its cloud `scan.ply`.
    nonisolated private static func namedCloud(_ item: ScanLibrary.Item) throws -> URL {
        let cloud = try ScanLibrary.plyURL(item)
        let folder = AppFiles.made(AppFiles.caches.appending(path: "share", directoryHint: .isDirectory))
        let out = folder.appending(path: "\(item.name).ply")
        out.delete()
        try FileManager.default.copyItem(at: cloud, to: out)
        return out
    }
}

private struct ScanSharingModifier: ViewModifier {
    @Bindable var sharer: ScanSharer

    func body(content: Content) -> some View {
        content
            .overlay {
                if sharer.preparing {
                    CameraPanel {
                        ProgressPanel(title: String(localized: "Preparing to share"), value: nil)
                    }
                    .frame(maxWidth: 320)
                    .padding(Theme.Spacing.l)
                }
            }
            .sheet(item: $sharer.file) { file in
                ShareSheet(urls: [file.url])
                    .presentationDetents([.medium, .large])
            }
            .alert("Could Not Share", isPresented: Binding(get: { sharer.failure != nil }, set: { if !$0 { sharer.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(sharer.failure ?? "")
            }
    }
}

extension View {
    func scanSharing(_ sharer: ScanSharer) -> some View {
        modifier(ScanSharingModifier(sharer: sharer))
    }
}

/// The share actions of one scan, for a menu, a context menu or a toolbar.
struct ScanShareButtons: View {
    let item: ScanLibrary.Item
    let sharer: ScanSharer

    var body: some View {
        if item.cloud != nil {
            Button {
                sharer.share(item, everything: false)
            } label: {
                Label("Share Point Cloud (PLY)", systemImage: "cube")
            }
        }
        if item.isSession {
            Button {
                sharer.share(item, everything: true)
            } label: {
                Label("Share Whole Scan (ZIP)", systemImage: "doc.zipper")
            }
        }
    }
}
