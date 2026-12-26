import SwiftUI

/// The scans on this iPhone, newest first: open, share or delete them.
struct LibraryView: View {
    private let embedded: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    /// nil until the folders have been read once.
    @State private var items: [ScanLibrary.Item]?
    @State private var search = ""
    @State private var sharer = ScanSharer()
    @State private var deleting: ScanLibrary.Item?
    @State private var deleteFailure: String?

    /// From this many scans on, a search field helps.
    private static let searchFrom = 8

    /// `embedded`: pushed onto a navigation stack that is there already.
    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack {
                content
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(role: .close) { dismiss() }
                        }
                    }
            }
        }
    }

    private var content: some View {
        List {
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { item in row(item) }
                } footer: {
                    Text("The files are also in the Files app, in the Easy Scanner folder.")
                }
            }
        }
        .overlay { placeholder }
        .navigationTitle("Scans")
        .navigationDestination(for: ScanLibrary.Item.self) { item in
            ScanDetailView(item: item)
        }
        .modifier(LibrarySearch(active: (items?.count ?? 0) >= Self.searchFrom, text: $search))
        .refreshable { await reload() }
        // runs again on the way back from a scan, which may have been deleted there
        .task { await reload() }
        .scanSharing(sharer)
        .alert("Could Not Delete", isPresented: Binding(get: { deleteFailure != nil }, set: { if !$0 { deleteFailure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteFailure ?? "")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen-library")
    }

    private var shown: [ScanLibrary.Item] {
        let all = items ?? []
        let wanted = search.trimmingCharacters(in: .whitespaces)
        if wanted.isEmpty || all.count < Self.searchFrom { return all }
        return all.filter {
            $0.name.localizedStandardContains(wanted) || ScanLibrary.dateText($0).localizedStandardContains(wanted)
        }
    }

    @ViewBuilder private var placeholder: some View {
        if items == nil {
            ProgressView("Loading scans…")
        } else if items?.isEmpty == true {
            EmptyState(String(localized: "No Scans Yet"), symbol: "cube.transparent",
                       message: String(localized: "Finish a guided scan and it appears here. Expert-mode exports are listed too."),
                       actionTitle: embedded ? nil : String(localized: "Back to Scanner"),
                       action: embedded ? nil : { dismiss() })
        } else if shown.isEmpty {
            ContentUnavailableView.search(text: search)
        }
    }

    private func row(_ item: ScanLibrary.Item) -> some View {
        NavigationLink(value: item) {
            LibraryRow(item: item, stacked: typeSize.isAccessibilitySize)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // no destructive role: the row must stay until the deletion is confirmed
            Button {
                deleting = item
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .tint(.red)
            Button {
                sharer.share(item, everything: item.isSession)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .tint(Theme.neutral)
            .disabled(!item.isSession && item.cloud == nil)
        }
        .contextMenu {
            ScanShareButtons(item: item, sharer: sharer)
            Button(role: .destructive) {
                deleting = item
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
        .confirmationDialog("Delete This Scan?",
                            isPresented: Binding(get: { deleting?.id == item.id }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete Scan", role: .destructive) { delete(item) }
        } message: {
            Text(ScanLibrary.deleteMessage(item))
        }
    }

    private func reload() async {
        let found = await Task.detached(priority: .userInitiated) { ScanLibrary.list() }.value
        items = found
    }

    private func delete(_ item: ScanLibrary.Item) {
        Task {
            let failure = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try ScanLibrary.delete(item)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            deleteFailure = failure
            if failure == nil {
                AccessibilityNotification.Announcement(String(localized: "Deleted \(item.name)")).post()
            }
            await reload()
        }
    }
}

/// The search field, only where there is enough to search.
private struct LibrarySearch: ViewModifier {
    let active: Bool
    @Binding var text: String

    func body(content: Content) -> some View {
        if active {
            content.searchable(text: $text, prompt: "Date or name")
        } else {
            content
        }
    }
}

/// Picture, date, name and what the scan holds; stacked at large text sizes.
private struct LibraryRow: View {
    let item: ScanLibrary.Item
    let stacked: Bool

    var body: some View {
        let layout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.s))
            : AnyLayout(HStackLayout(alignment: .center, spacing: Theme.Spacing.m))
        layout {
            ScanThumbnail(item: item)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(ScanLibrary.dateText(item))
                    .font(.headline)
                Text(verbatim: item.name)
                    .font(.footnote)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .foregroundStyle(.secondary)
                Text(verbatim: "\(ScanLibrary.metaText(item)) · \(ScanLibrary.sizeText(item))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                if !item.saved {
                    Label("Not finished", systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(Theme.warning)
                }
            }
        }
        .padding(.vertical, Theme.Spacing.xs)
        .accessibilityElement(children: .combine)
    }
}
