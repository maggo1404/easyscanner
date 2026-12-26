import SwiftUI
import UIKit

/// The controls of the step or mode on screen: what to do, how it goes, and
/// the one main action pinned at the bottom.
struct ControlColumn: View {
    @Bindable var model: ScanModel
    let open: (AppDestination) -> Void
    /// The step's title is in the navigation bar, not above the instruction.
    private let titleInBar: Bool

    /// The panel's measurements and the rest of the instruction, both on request.
    @State private var showDetails = false
    @State private var showMore = false
    @State private var askingStop = false
    /// A destructive expert action waiting for its confirmation.
    @State private var confirming: PanelAction?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL

    init(model: ScanModel, open: @escaping (AppDestination) -> Void, titleInBar: Bool) {
        self.model = model
        self.open = open
        self.titleInBar = titleInBar
    }

    var body: some View {
        content
            .navigationTitle(titleInBar ? title : "")
            .safeAreaBar(edge: .bottom) { actionBar }
            .onChange(of: model.step) { _, _ in
                showMore = false
                announce([model.panel.title, model.panel.hint])
            }
            .onChange(of: wrongBoard) { _, wrong in
                if wrong { announce([String(localized: "Wrong board")]) }
            }
            .confirmationDialog(
                confirming?.title ?? "", isPresented: confirmationShown, titleVisibility: .visible, presenting: confirming
            ) { action in
                Button(action.title, role: .destructive) { model.perform(action) }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                Text(consequence(action))
            }
    }

    private var denied: Bool { model.cameraPermission == .denied }

    private var title: String {
        if denied { return String(localized: "Camera Access Is Off") }
        if model.hostedActive { return String(localized: "Hosted Mode") }
        return model.panel.title
    }

    private var wrongBoard: Bool {
        model.chips.contains { $0.kind == .board && $0.tone == .danger }
    }

    private func announce(_ parts: [String]) {
        AccessibilityNotification.Announcement(parts.filter { !$0.isEmpty }.joined(separator: ". ")).post()
    }

    @ViewBuilder private var content: some View {
        if model.showSetupForm, !model.hostedActive, !denied {
            SetupFormView(model: model, titleInBar: titleInBar)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.l) {
                    if denied {
                        deniedText
                    } else if model.hostedActive {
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

    /// The instruction stands directly under the title; the numbers wait to be asked for.
    @ViewBuilder private var stepContent: some View {
        // at accessibility sizes one of the two is all that shows without scrolling
        if !typeSize.isAccessibilitySize { strip }
        header(kicker)
        if let status = model.statusText {
            Label(status, systemImage: "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else if !model.panel.hint.isEmpty, !saving {
            note(model.panel.hint)
        }
        if !model.isExpert, model.step == .done, model.lastSaved != nil {
            SecondaryActionButton(String(localized: "Show in Library"), symbol: "square.stack.3d.up") {
                open(.library)
            }
        }
        if typeSize.isAccessibilitySize { strip }
        if model.statusText == nil, !model.panel.more.isEmpty {
            DisclosureGroup(isExpanded: $showMore) {
                note(model.panel.more)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } label: {
                disclosureLabel(String(localized: "More"))
            }
            .padding(.vertical, -Theme.Spacing.s)
        }
        if typeSize.isAccessibilitySize {
            // at these sizes the pinned bar has no room for it
            progressPanels
        }
        readout
        extras
        if typeSize.isAccessibilitySize {
            secondaryRow
        }
    }

    /// The expert tools are their numbers; a guided step keeps the engine's
    /// messages in sight and its measurements behind "Show Details".
    @ViewBuilder private var readout: some View {
        let live = model.panel.live
        if model.isExpert {
            if !live.isEmpty { LiveReadout(text: live, part: .all) }
        } else {
            if LiveReadout.has(.messages, in: live) { LiveReadout(text: live, part: .messages) }
            if LiveReadout.has(.measurements, in: live) {
                DisclosureGroup(isExpanded: $showDetails) {
                    LiveReadout(text: live, part: .measurements)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    disclosureLabel(detailsTitle)
                }
                .padding(.vertical, -Theme.Spacing.s)
            }
        }
    }

    @ViewBuilder private var strip: some View {
        if !model.steps.isEmpty {
            StepStrip(model.steps) { model.selectStep($0) }
        }
    }

    /// Tall enough for a finger.
    private func disclosureLabel(_ title: String) -> some View {
        Text(title).frame(minHeight: Theme.minTarget)
    }

    private var detailsTitle: String {
        showDetails ? String(localized: "Hide Details") : String(localized: "Show Details")
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            // an instruction is read, not glanced at: the system's secondary grey is too light on white
            .foregroundStyle(Theme.neutral)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// Left out where it only says again what the title or the steps say.
    private var kicker: String {
        let text = model.panel.kicker
        return text == title || !model.steps.isEmpty ? "" : text
    }

    @ViewBuilder private func header(_ kicker: String) -> some View {
        if !kicker.isEmpty || !titleInBar {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                if !kicker.isEmpty {
                    Text(kicker)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if !titleInBar {
                    Text(title)
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                }
            }
        }
    }

    @ViewBuilder private var progressPanels: some View {
        if saving {
            ProgressPanel(title: String(localized: "Saving the scan"), value: nil)
        }
        if let progress = model.panel.progress {
            ProgressPanel(title: progressTitle, detail: progressDetail(progress), value: progress.fraction)
        }
    }

    /// What the model's panel has no button for.
    @ViewBuilder private var extras: some View {
        if !model.isExpert, model.step == .focus {
            SecondaryActionButton(String(localized: "Autofocus Again"), symbol: "camera.metering.center.weighted") {
                model.autofocus()
            }
        }
        if model.showScanBar {
            ActionRow {
                SecondaryActionButton(String(localized: "Scan Setup"), symbol: "slider.horizontal.3") {
                    model.reopenSetup()
                }
                .disabled(!model.setupButtonEnabled)
                SecondaryActionButton(String(localized: "Recalibrate"), symbol: "arrow.counterclockwise") {
                    model.recalibrate()
                }
                .disabled(!model.recalibrateEnabled)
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
        header("")
        note(String(localized: "A PC is controlling this \(DeviceName.current). The scan stands still meanwhile."))
    }

    @ViewBuilder private var deniedText: some View {
        header("")
        note(String(localized: "Easy Scanner measures with the camera. Allow camera access in Settings."))
    }

    // MARK: Actions

    private var actionBar: some View {
        VStack(spacing: Theme.Spacing.m) {
            if denied {
                PrimaryActionButton(String(localized: "Open Settings")) {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                }
            } else if model.hostedActive {
                SecondaryActionButton(String(localized: "Stop Hosted Mode")) {
                    if HostedService.shared.stopEndsSomething { askingStop = true } else { stopHosted() }
                }
                .confirmsHostedStop($askingStop) { stopHosted() }
                PrimaryActionButton(String(localized: "Open Hosted Mode")) { open(.hosted) }
            } else {
                if !typeSize.isAccessibilitySize { progressPanels }
                if titleInBar {
                    // beside the camera the height is short
                    PackedActions(packed) { action in
                        if action.id == model.panel.primary?.id { primaryButton(action) } else { secondaryButton(action) }
                    }
                } else {
                    if !typeSize.isAccessibilitySize, !model.showSetupForm { secondaryRow }
                    if let primary = model.panel.primary {
                        primaryButton(primary)
                    }
                }
            }
        }
        .environment(\.lowActions, titleInBar)
        // pinned: larger than this it would leave no room for the instruction
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .padding(.horizontal, Theme.Spacing.l)
        .padding(.vertical, Theme.Spacing.m)
        // a button as wide as an iPad's panel is no easier to hit
        .frame(maxWidth: 500)
        .frame(maxWidth: .infinity)
    }

    /// In pairs, the main action last. One that destroys comes first: farthest from it.
    private var packed: [PanelAction] {
        let others = model.showSetupForm ? [] : model.panel.secondary
        return others.filter(\.destructive) + others.filter { !$0.destructive } + (model.panel.primary.map { [$0] } ?? [])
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
                Button("Take a Photo Now", systemImage: "camera") { model.performLongPress(action) }
            }
        } else {
            content
        }
    }
}

/// The model's live read-out: its "LABEL      value" lines as rows that reflow
/// with large text, the engine's messages as they are.
private struct LiveReadout: View {
    /// Which lines: the labelled values, the engine's own words, or both.
    enum Part { case all, measurements, messages }

    let text: String
    let part: Part

    static func has(_ part: Part, in text: String) -> Bool {
        !LiveReadout(text: text, part: part).lines.isEmpty
    }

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
                        .foregroundStyle(Theme.neutral)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.subheadline)
    }

    private var lines: [Line] {
        let all = text.split(separator: "\n").enumerated().map { index, piece in
            Self.line(index, String(piece))
        }
        switch part {
        case .all: return all
        case .measurements: return all.filter { $0.label != nil }
        case .messages: return all.filter { $0.label == nil }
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
