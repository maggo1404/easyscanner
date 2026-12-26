import SwiftUI

/// The app: one `ScanModel` for the whole run, the scan screen as its root.
@main
struct EasyScannerApp: App {
    @State private var model: ScanModel
    /// The unit tests run inside the app: it must not open the camera under them.
    private let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    init() {
        AppSettings.registerDefaults()
#if targetEnvironment(simulator)
        // the demo's clean state must be on disk before the model reads it
        DemoScreens.prepare()
#endif
        _model = State(initialValue: ScanModel())
    }

    var body: some Scene {
        WindowGroup {
            // the hosted screen takes the camera from the scan through the model
            content
                .environment(model)
                .tint(Theme.accent)
        }
    }

    @ViewBuilder private var content: some View {
#if targetEnvironment(simulator)
        if let screen = DemoScreens.requested {
            DemoRoot(model: model, screen: screen)
                .preferredColorScheme(DemoScreens.dark ? .dark : .light)
        } else {
            standard
        }
#else
        standard
#endif
    }

    @ViewBuilder private var standard: some View {
        if isTestHost {
            Color.clear
        } else {
            RootView(model: model)
        }
    }
}

/// The scan screen with what covers it. The camera belongs to the scan screen
/// only while it is uncovered and the app is in front, as Android's activities
/// hand it over in onPause and onResume.
struct RootView: View {
    let model: ScanModel
    /// The accessibility identifier UI tests wait for.
    let marker: String

    @State private var presented: AppDestination?
    /// A file to show once the open cover has gone.
    @State private var waitingFile: URL?
    @Environment(\.scenePhase) private var scenePhase

    init(model: ScanModel, marker: String = "screen-scan") {
        self.model = model
        self.marker = marker
    }

    var body: some View {
        ScanScreen(model: model, open: { presented = $0 })
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(marker)
            .onAppear {
                if presented == nil { model.appear() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background {
                    model.disappear()
                } else if phase == .active, presented == nil {
                    model.appear()
                }
            }
            // covered: the camera closes, so that the hosted mode can have it
            .onChange(of: presented) { _, destination in
                if destination != nil { model.disappear() }
            }
            .fullScreenCover(item: $presented, onDismiss: resume) { destination in
                PresentedScreen(destination: destination)
            }
            .onOpenURL(perform: openFile)
    }

    private func resume() {
        if let file = waitingFile {
            waitingFile = nil
            presented = .file(file)
            return
        }
        // settings first, while the camera is still closed, so that it opens once
        model.settingsChanged()
        if scenePhase != .background { model.appear() }
    }

    /// A PLY opened from Files or another app. A copy is shown, so that nothing
    /// done in the viewer touches the original.
    private func openFile(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "ply" else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let folder = AppFiles.made(AppFiles.caches.appending(path: "opened", directoryHint: .isDirectory))
        let copy = folder.appending(path: url.lastPathComponent)
        do {
            if copy.exists { try FileManager.default.removeItem(at: copy) }
            try FileManager.default.copyItem(at: url, to: copy)
        } catch {
            model.toast = ToastMessage(String(localized: "Could not open the file: \(error.localizedDescription)"), tone: .danger)
            return
        }
        // one cover at a time: an open one gives way first
        if presented == nil {
            presented = .file(copy)
        } else {
            waitingFile = copy
            presented = nil
        }
    }
}

/// A screen over the scan screen. Library, settings and hosted mode bring
/// their own navigation stack and close button.
struct PresentedScreen: View {
    let destination: AppDestination
    @Environment(\.dismiss) private var dismiss

    init(destination: AppDestination) {
        self.destination = destination
    }

    var body: some View {
        switch destination {
        case .library:
            LibraryView()
        case .settings:
            SettingsView()
        case .hosted:
            HostedView()
        case .file(let url):
            NavigationStack {
                ScanDetailView(item: ScanLibrary.export(url))
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(role: .close) { dismiss() }
                        }
                    }
            }
        }
    }
}
