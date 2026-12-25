import SwiftUI
import UIKit

/// The camera picture with the engine's overlay, and over them the little a
/// person scanning needs: status chips, the cloud's colour legend and, on
/// request, the full read-out.
struct CameraArea: View {
    let model: ScanModel
    let open: (AppDestination) -> Void

    @Environment(\.openURL) private var openURL

    init(model: ScanModel, open: @escaping (AppDestination) -> Void) {
        self.model = model
        self.open = open
    }

    var body: some View {
        ZStack {
            // the preview and the overlay must have identical frames
            ZStack {
                Color.black
                CameraPreview(camera: model.camera)
                if !blocked {
                    OverlayView(result: { model.latest }, drawn: { model.drawn($0) })
                }
            }
            .ignoresSafeArea()
            // a tap on the picture shows the read-out; the More menu does the same
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { model.toggleHud() }
                .accessibilityHidden(true)
            if model.cameraPermission == .denied {
                denied
            } else if model.hostedActive {
                hosted
            } else {
                readouts
            }
        }
        .clipped()
    }

    private var blocked: Bool { model.cameraPermission == .denied || model.hostedActive }

    // MARK: Read-outs

    private var readouts: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            // one container: the glass shapes are drawn together
            GlassEffectContainer(spacing: Theme.Spacing.xs) { chipRows }
            if model.showHud, !model.hudText.isEmpty { hud }
            Spacer(minLength: 0)
            if model.legendVisible {
                CloudLevelLegend(overCamera: true)
            }
        }
        .padding(Theme.Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // larger than this the chips would hide the picture; the panel and the read-out carry the same facts
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// The frame rate is an engineering number: with the read-out only.
    private var chips: [ScanChip] {
        var list = model.chips.filter { $0.kind != .fps || model.showHud }
        if let pc = model.pcChip { list.append(pc) }
        return list
    }

    private var chipRows: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Spacing.s) { chipList }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) { chipList }
        }
    }

    private var chipList: some View {
        ForEach(chips) { chip in
            StatusChip(chip.text, tone: tone(chip.tone), symbol: symbol(chip), overCamera: true)
        }
    }

    private func tone(_ tone: ScanChip.Tone) -> Tone {
        switch tone {
        case .success, .cloudConfirmed: .success
        case .warning: .warning
        case .danger: .danger
        case .accent: .accent
        case .muted, .cloudPending: .neutral
        }
    }

    /// Success, warning and danger keep their own shapes; the rest says what it is about.
    private func symbol(_ chip: ScanChip) -> String? {
        switch chip.tone {
        case .success, .warning, .danger, .cloudConfirmed: return nil
        case .muted, .accent, .cloudPending: break
        }
        switch chip.kind {
        case .board: return "viewfinder"
        case .gyro: return "gyroscope"
        case .cloud: return "circle.dashed"
        case .gate: return "hand.raised"
        case .fps: return "speedometer"
        case .pc: return "desktopcomputer"
        }
    }

    private var hud: some View {
        ScrollView {
            Text(model.hudText)
                .font(.caption2.monospaced())
                .foregroundStyle(.white)
                .padding(Theme.Spacing.s)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: 460, maxHeight: 220)
        .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
    }

    // MARK: No camera

    private var denied: some View {
        notice(
            String(localized: "Camera access is off"), symbol: "camera.fill",
            message: String(localized: "Easy Scanner measures with the camera. Allow camera access in Settings."),
            action: String(localized: "Open Settings")
        ) {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }

    private var hosted: some View {
        notice(
            String(localized: "A PC is using the camera"), symbol: "desktopcomputer",
            message: String(localized: "Hosted mode is on. Stop it to scan on this iPhone."),
            action: String(localized: "Open hosted mode")
        ) {
            open(.hosted)
        }
    }

    private func notice(_ title: String, symbol: String, message: String, action: String, perform: @escaping () -> Void) -> some View {
        ScrollView {
            EmptyState(title, symbol: symbol, message: message, actionTitle: action, action: perform)
                .padding(Theme.Spacing.l)
        }
        .defaultScrollAnchor(.center)
        // the picture's ground is black in both appearances
        .environment(\.colorScheme, .dark)
    }
}
