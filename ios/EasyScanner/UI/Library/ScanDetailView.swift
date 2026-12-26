import SwiftUI

/// One scan: its point cloud to turn, its photos, what it holds, and the way
/// to share or delete it. Belongs on a navigation stack.
struct ScanDetailView: View {
    private enum Pane: Hashable { case cloud, photos }

    private let item: ScanLibrary.Item
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var height
    @State private var pane: Pane
    @State private var cloud: PlyCloud?
    @State private var heights = HeightRamp.ZRange(lo: 0, hi: 0)
    @State private var loadFailure: String?
    @State private var coloring = CloudColoring.height
    @State private var pointSize: Double = 2.2
    @State private var turns: SessionPhotos.Orientation?
    @State private var shownPhoto: ScanPhotoIndex?
    @State private var showingInfo = false
    @State private var confirmingDelete = false
    @State private var deleteFailure: String?
    @State private var sharer = ScanSharer()

    init(item: ScanLibrary.Item) {
        self.item = item
        _pane = State(initialValue: item.cloud == nil && !item.photos.isEmpty ? .photos : .cloud)
    }

    private var hasTabs: Bool { item.cloud != nil && !item.photos.isEmpty }

    var body: some View {
        Group {
            if pane == .photos {
                ScanPhotoGrid(photos: item.photos, turns: turns) { shownPhoto = ScanPhotoIndex(id: $0) }
            } else {
                cloudPane
            }
        }
        .safeAreaInset(edge: .top) {
            if hasTabs {
                Picker("View", selection: $pane) {
                    Text("Cloud").tag(Pane.cloud)
                    Text("Photos").tag(Pane.photos)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
                .padding(.horizontal, Theme.Spacing.l)
                .padding(.vertical, Theme.Spacing.s)
            }
        }
        .navigationTitle(Text(ScanLibrary.dateText(item)))
        .navigationSubtitle(Text(ScanLibrary.metaText(item)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarItems }
        .task { await load() }
        .fullScreenCover(item: $shownPhoto) { start in
            ScanPhotoViewer(photos: item.photos, turns: turns, index: start.id)
        }
        .sheet(isPresented: $showingInfo) {
            ScanInfoSheet(item: item)
        }
        .scanSharing(sharer)
        .confirmationDialog("Delete This Scan?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Scan", role: .destructive) { delete() }
        } message: {
            Text(ScanLibrary.deleteMessage(item))
        }
        .alert("Could Not Delete", isPresented: Binding(get: { deleteFailure != nil }, set: { if !$0 { deleteFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteFailure ?? "")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen-viewer")
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                ScanShareButtons(item: item, sharer: sharer)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .disabled(!item.isSession && item.cloud == nil)
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button {
                    showingInfo = true
                } label: {
                    Label("Get Info", systemImage: "info.circle")
                }
                if cloud != nil {
                    Picker(selection: $pointSize) {
                        Text("Small").tag(1.4)
                        Text("Medium").tag(2.2)
                        Text("Large").tag(3.5)
                    } label: {
                        Label("Point Size", systemImage: "circle.grid.3x3")
                    }
                    .pickerStyle(.menu)
                }
                Divider()
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("Delete Scan", systemImage: "trash")
                }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
    }

    private var cloudPane: some View {
        ZStack(alignment: .bottomLeading) {
            Theme.canvas
                .ignoresSafeArea()
            if let cloud, cloud.count > 0 {
                CloudView(cloud: cloud, coloring: coloring, pointSize: CGFloat(pointSize))
                    .id(item.cloud)
                    .ignoresSafeArea()
                controls(cloud)
            } else if let loadFailure {
                EmptyState(String(localized: "Could Not Read the Cloud"), symbol: "exclamationmark.triangle", message: loadFailure)
            } else if item.cloud == nil || cloud != nil {
                EmptyState(String(localized: "No Cloud in This Scan"), symbol: "cube.transparent",
                           message: String(localized: "The scan has no confirmed points."))
            } else {
                ProgressView("Loading the cloud…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Bottom leading, clear of the cloud view's reset button; scrolls when the text is too large to fit.
    private func controls(_ cloud: PlyCloud) -> some View {
        CameraPanel {
            ViewThatFits(in: .vertical) {
                controlList(cloud)
                ScrollView { controlList(cloud) }
            }
        }
        // a phone on its side: beside the cloud, not over it
        .frame(maxWidth: height == .compact && !typeSize.isAccessibilitySize ? 260 : 420, maxHeight: typeSize.isAccessibilitySize ? 280 : 220, alignment: .bottomLeading)
        .padding(.leading, Theme.Spacing.l)
        .padding(.trailing, Theme.minTarget + Theme.Spacing.xl)
        .padding(.bottom, Theme.Spacing.m)
    }

    private func controlList(_ cloud: PlyCloud) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            if cloud.hasColour {
                Picker("Cloud colours", selection: $coloring) {
                    Text("Height").tag(CloudColoring.height)
                    Text("RGB").tag(CloudColoring.own)
                }
                .pickerStyle(.segmented)
            }
            if coloring == .height {
                HeightLegend(lo: heights.lo, hi: heights.hi)
            }
            if cloud.count < cloud.total {
                Text("\(cloud.total) points, showing \(cloud.count)")
                    .font(.footnote)
                    .monospacedDigit()
            }
            if !typeSize.isAccessibilitySize {
                Text("Drag to orbit · pinch to zoom · double tap to frame")
                    .font(.caption)
                    .foregroundStyle(.primary)
            }
        }
    }

    private func load() async {
        if turns == nil, let dir = item.dir, !item.photos.isEmpty {
            let photos = item.photos
            let screen = ScanThumbnails.displayDegrees()
            turns = await Task.detached(priority: .userInitiated) {
                SessionPhotos.orientation(dir: dir, photos: photos, displayDegrees: screen)
            }.value
        }
        guard cloud == nil, let url = item.cloud else { return }
        let read = await Task.detached(priority: .userInitiated) {
            Result<(PlyCloud, HeightRamp.ZRange), Error> {
                let c = try PlyCloud.read(url, maxPoints: ScanDetailView.maxPointsToRead)
                return (c, HeightRamp.range(c.positions))
            }
        }.value
        switch read {
        case .success(let (made, range)):
            heights = range
            cloud = made
        case .failure(let error):
            loadFailure = error.localizedDescription
        }
    }

    /// Bigger clouds are thinned by a stride, as on Android.
    nonisolated private static var maxPointsToRead: Int { 1_500_000 }

    private func delete() {
        Task {
            let failure = await Task.detached(priority: .userInitiated) { [item] () -> String? in
                do {
                    try ScanLibrary.delete(item)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let failure {
                deleteFailure = failure
            } else {
                AccessibilityNotification.Announcement(String(localized: "Deleted \(item.name)")).post()
                dismiss()
            }
        }
    }
}

/// What the scan is made of, as the library knows it.
private struct ScanInfoSheet: View {
    let item: ScanLibrary.Item
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Name", value: item.name)
                LabeledContent("Taken", value: ScanLibrary.dateText(item))
                LabeledContent("Age", value: item.captured.formatted(.relative(presentation: .named)))
                LabeledContent("Kind", value: item.isSession ? String(localized: "Scan session") : String(localized: "Export"))
                if item.isSession {
                    LabeledContent("Status", value: item.saved ? String(localized: "Finished") : String(localized: "Not finished"))
                }
                LabeledContent("Points", value: item.points?.formatted() ?? String(localized: "no cloud"))
                LabeledContent("Photos", value: item.photos.count.formatted())
                LabeledContent("Size", value: ScanLibrary.sizeText(item))
            }
            .navigationTitle("Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
