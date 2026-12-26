import SwiftUI

/// The app's settings, drawn from `SettingsCatalog`.
struct SettingsView: View {
    private let embedded: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var store = SettingsStore()

    /// `embedded`: pushed onto a navigation stack that is there already.
    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    var body: some View {
        if embedded {
            root
        } else {
            NavigationStack {
                root
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(role: .close) { dismiss() }
                        }
                    }
            }
        }
    }

    private var root: some View {
        SettingsScreenView(screen: SettingsCatalog.main, store: store)
            .navigationDestination(for: SettingDestination.self) { destination in
                switch destination {
                case .screen(let id):
                    if let screen = SettingsCatalog.screen(id) {
                        SettingsScreenView(screen: screen, store: store)
                    }
                case .hostedMode:
                    HostedView(embedded: true)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("screen-settings")
    }
}

/// One screen of the catalog: its sections as a form.
private struct SettingsScreenView: View {
    let screen: SettingsScreen
    let store: SettingsStore
    /// The key of the text field being typed into.
    @FocusState var typing: String?
    @State var warning: String?

    var body: some View {
        Form {
            ForEach(screen.sections) { section in
                let items = section.items.filter { store.holds($0.visibleWhen) }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { item in
                            SettingRow(item: item, store: store, typing: $typing) { warning = $0 }
                                .disabled(!store.holds(item.enabledWhen))
                        }
                    } header: {
                        if let title = section.title { Text(title) }
                    } footer: {
                        if let footer = section.footer { Text(footer) }
                    }
                }
            }
            if screen.id == SettingsCatalog.aboutId {
                Section {
                    NavigationLink("Open-Source Licences") { LicencesView() }
                } footer: {
                    Text("The app uses the system's fonts; the libraries it is built from are listed here.")
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(Text(screen.title))
        .toolbar {
            // the number pads have no return key
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { typing = nil }
            }
        }
        .alert("PC Address Needed", isPresented: Binding(get: { warning != nil }, set: { if !$0 { warning = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(warning ?? "")
        }
    }
}
