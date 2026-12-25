import SwiftUI

/// The controls of the step or mode on screen: what to do, how it goes, and
/// the one main action pinned at the bottom.
struct ControlColumn: View {
    @Bindable var model: ScanModel
    let open: (AppDestination) -> Void

    /// A destructive expert action waiting for its confirmation.
    @State private var confirming: PanelAction?
    @Environment(\.dynamicTypeSize) private var typeSize

    init(model: ScanModel, open: @escaping (AppDestination) -> Void) {
        self.model = model
        self.open = open
    }

    var body: some View {
        content
            .safeAreaInset(edge: .bottom, spacing: 0) { actionBar }
            .confirmationDialog(
                confirming?.title ?? "", isPresented: confirmationShown, titleVisibility: .visible, presenting: confirming
            ) { action in
                Button(action.title, role: .destructive) { model.perform(action) }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(consequence(action))
            }
    }

    @ViewBuilder private var content: some View {
        if model.showSetupForm, !model.hostedActive {
            SetupFormView(model: model)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                    if model.hostedActive {
                        hostedText
                    } else {
                        stepContent
                    }
                }
                .padding(Theme.Spacing.l)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: Content

    @ViewBuilder private var stepContent: some View {
        if !model.steps.isEmpty {
            StepStrip(model.steps) { model.selectStep($0) }
        }
        header(model.panel.kicker, model.panel.title)
        if let status = model.statusText {
            Label(status, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        if saving {
            ProgressPanel(title: String(localized: "Saving the scan"), value: nil)
        }
        if let progress = model.panel.progress {
            ProgressPanel(title: progressTitle, detail: progressDetail(progress), value: progress.fraction)
        }
        if !model.panel.live.isEmpty {
            LiveReadout(text: model.panel.live)
        }
        if model.statusText == nil, !model.panel.hint.isEmpty, !saving {
            Text(model.panel.hint)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        extras
        if typeSize.isAccessibilitySize {
            secondaryRow
        }
    }

    private func header(_ kicker: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            if !kicker.isEmpty {
                Text(kicker)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
        }
    }

    /// What the model's panel has no button for.
    @ViewBuilder private var extras: some View {
        if !model.isExpert, model.step == .focus {
            SecondaryActionButton(String(localized: "Autofocus again"), symbol: "camera.metering.center.weighted") {
                model.autofocus()
            }
        }
        if model.showScanBar {
            ActionRow {
                SecondaryActionButton(String(localized: "Scan setup"), symbol: "slider.horizontal.3") {
                    model.reopenSetup()
                }
                .disabled(!model.setupButtonEnabled)
                SecondaryActionButton(String(localized: "Recalibrate"), symbol: "arrow.counterclockwise") {
                    model.recalibrate()
                }
                .disabled(!model.recalibrateEnabled)
            }
        }
        if !model.isExpert, model.step == .done, model.lastSaved != nil {
            SecondaryActionButton(String(localized: "Show in library"), symbol: "square.stack.3d.up") {
                open(.library)
            }
        }
    }

    /// The model's copy note stands for "still writing" until the session is saved.
    private var saving: Bool {
        !model.isExpert && model.step == .done && model.lastSaved == nil && model.panel.hint == String(localized: "Saving…")
    }

    private var progressTitle: String {
        let laser = model.isExpert ? model.mode == .laser : model.step == .laser
        return laser ? String(localized: "Stripes collected") : String(localized: "Views collected")
    }

    private func progressDetail(_ progress: PanelProgress) -> String {
        String(localized: "\(String(progress.current)) of \(String(progress.total))")
    }

    @ViewBuilder private var hostedText: some View {
        header("", String(localized: "Hosted mode"))
        Text("A PC is controlling this iPhone. The scan stands still meanwhile.")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Actions

    private var actionBar: some View {
        VStack(spacing: Theme.Spacing.m) {
            if model.hostedActive {
                SecondaryActionButton(String(localized: "Stop hosted mode"), action: stopHosted)
                PrimaryActionButton(String(localized: "Open hosted mode")) { open(.hosted) }
            } else {
                if !typeSize.isAccessibilitySize, !model.showSetupForm {
                    secondaryRow
                }
                if let primary = model.panel.primary {
                    primaryButton(primary)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.m)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder private var secondaryRow: some View {
        if !model.panel.secondary.isEmpty, !model.hostedActive {
            ActionRow {
                ForEach(model.panel.secondary) { action in
                    secondaryButton(action)
                }
            }
        }
    }

    private func primaryButton(_ action: PanelAction) -> some View {
        PrimaryActionButton(action.title) { model.perform(action) }
            .disabled(!action.enabled)
            .modifier(LongPress(model: model, action: action))
    }

    private func secondaryButton(_ action: PanelAction) -> some View {
        SecondaryActionButton(action.title, symbol: symbol(action.id), role: action.destructive ? .destructive : nil) {
            // Discard is asked about by the model; the expert tools are asked about here
            if action.destructive, action.id != .discard {
                confirming = action
            } else {
                model.perform(action)
            }
        }
        .disabled(!action.enabled)
        .modifier(LongPress(model: model, action: action))
    }

    private func symbol(_ id: ScanModel.ActionID) -> String? {
        switch id {
        case .sharePly, .shareZip: "square.and.arrow.up"
        default: nil
        }
    }

    private var confirmationShown: Binding<Bool> {
        Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } })
    }

    private func consequence(_ action: PanelAction) -> String {
        switch action.id {
        case .forgetIntrinsics: String(localized: "The saved camera calibration is deleted.")
        case .forgetPlane: String(localized: "The saved laser plane is deleted.")
        case .cloudClear: String(localized: "All points of the cloud are deleted.")
        default: ""
        }
    }

    private func stopHosted() {
        HostedService.shared.stop()
        // the camera comes to the scan screen once the hosted mode has closed it
        model.disappear()
        model.appear()
    }
}

/// An action's second meaning on a long press, offered as a context menu so
/// that VoiceOver and pointers reach it too.
private struct LongPress: ViewModifier {
    let model: ScanModel
    let action: PanelAction

    func body(content: Content) -> some View {
        if action.longPress != nil {
            content.contextMenu {
                Button("Take a photo now", systemImage: "camera") { model.performLongPress(action) }
            }
        } else {
            content
        }
    }
}

/// The model's live read-out: its "LABEL      value" lines as rows that reflow
/// with large text, the engine's messages as they are.
private struct LiveReadout: View {
    let text: String

    private struct Line: Identifiable {
        let id: Int
        let label: String?
        let value: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            ForEach(lines) { line in
                if let label = line.label {
                    MetricRow(label, line.value)
                } else {
                    Text(line.value)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.subheadline)
    }

    private var lines: [Line] {
        text.split(separator: "\n").enumerated().map { index, part in
            Self.line(index, String(part))
        }
    }

    /// The model pads an upper-case label to eleven characters.
    private static func line(_ id: Int, _ raw: String) -> Line {
        let head = String(raw.prefix(11))
        let label = head.trimmingCharacters(in: .whitespaces)
        if raw.count > 11, head.hasSuffix(" "), !label.isEmpty, label == label.uppercased() {
            let value = String(raw.dropFirst(11)).trimmingCharacters(in: .whitespaces)
            return Line(id: id, label: String(label.prefix(1)) + label.dropFirst().lowercased(), value: value)
        }
        return Line(id: id, label: nil, value: raw)
    }
}
