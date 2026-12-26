import SwiftUI

/// What can cover the scan screen.
enum AppDestination: Identifiable, Hashable {
    case library, settings, hosted
    /// A PLY file opened from outside the app.
    case file(URL)

    var id: String {
        switch self {
        case .library: "library"
        case .settings: "settings"
        case .hosted: "hosted"
        case .file(let url): url.path
        }
    }
}

/// The scanner: the camera picture as the content, the controls of the step
/// beside it (landscape) or below it (portrait).
struct ScanScreen: View {
    @Bindable var model: ScanModel
    let open: (AppDestination) -> Void

    @State private var toast: ToastMessage?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(model: ScanModel, open: @escaping (AppDestination) -> Void) {
        self.model = model
        self.open = open
    }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let landscape = size.width > size.height
            // one layout type for both, so that the camera views survive a rotation
            let layout = landscape ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                CameraArea(model: model)
                    .frame(height: landscape ? nil : cameraHeight(size))
                NavigationStack {
                    // in landscape the bar carries the step's title, so that the panel gains its height
                    ControlColumn(model: model, open: open, titleInBar: landscape && !typeSize.isAccessibilitySize)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { toolbarItems }
                }
                .frame(width: landscape ? panelWidth(size) : nil)
            }
        }
        .toast($toast)
        .onChange(of: model.toast, initial: true) { _, message in
            guard let message else { return }
            toast = message
            model.toast = nil
        }
        .alert(model.alert?.title ?? "", isPresented: alertShown, presenting: model.alert) { asked in
            ForEach(asked.buttons) { button in
                Button(button.title, role: role(button.role)) {
                    model.answer(asked, button.id)
                }
            }
        } message: { asked in
            Text(asked.message)
        }
        .sheet(isPresented: $model.showBoardPicker) {
            BoardPickerView(model: model)
        }
        .sheet(item: $model.share) { request in
            ShareSheet(urls: request.urls)
                .presentationDetents([.medium, .large])
        }
    }

    /// The picture at its own shape, but never so tall that the controls get no room.
    private func cameraHeight(_ size: CGSize) -> CGFloat {
        let roomy = !typeSize.isAccessibilitySize && !model.showSetupForm
        // a short screen leaves the panel more of it
        let share: CGFloat = size.height < 700 ? 0.45 : 0.52
        let most = size.height * (roomy ? share : 0.3)
        return min(size.width * 4 / 3, most)
    }

    private func panelWidth(_ size: CGSize) -> CGFloat {
        let share: CGFloat = typeSize.isAccessibilitySize ? 0.5 : 0.4
        return min(max(size.width * share, 320), 460)
    }

    /// The answer closes the alert through the model, never the binding.
    private var alertShown: Binding<Bool> {
        Binding(get: { model.alert != nil }, set: { _ in })
    }

    private func role(_ role: ScanAlert.Button.Role) -> ButtonRole? {
        switch role {
        case .normal: nil
        case .destructive: .destructive
        case .cancel: .cancel
        }
    }

    // MARK: Toolbar

    private var detailsTitle: String {
        model.showHud ? String(localized: "Hide Read-Out") : String(localized: "Show Read-Out")
    }

    @ToolbarContentBuilder private var toolbarItems: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Library", systemImage: "square.stack.3d.up") { open(.library) }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Settings", systemImage: "gearshape") { open(.settings) }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button(detailsTitle, systemImage: "list.bullet.rectangle") {
                    model.toggleHud()
                }
                Menu("Focus", systemImage: "scope") {
                    Button("Autofocus", systemImage: "camera.metering.center.weighted") { model.autofocus() }
                    Button("Lock Focus Here", systemImage: "lock") { model.lockFocusHere() }
                    Button("Lock a Step Nearer", systemImage: "plus.magnifyingglass") { model.adjustFocus(by: 0.1) }
                    Button("Lock a Step Farther", systemImage: "minus.magnifyingglass") { model.adjustFocus(by: -0.1) }
                    Button("Release Focus", systemImage: "lock.open") { model.releaseFocus() }
                }
                .disabled(model.hostedActive || model.scanOn)
                Button("Hosted Mode", systemImage: "desktopcomputer") { open(.hosted) }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
    }
}
