import SwiftUI
import UIKit

/// The hosted mode's screen: its switch, the address a PC needs, the camera
/// and its lock, and what the PC streams back over the preview.
struct HostedView: View {
    private let embedded: Bool
    @Environment(\.dismiss) private var dismiss
    /// The scan screen's model when it is in reach: it has to give up the camera.
    @Environment(ScanModel.self) private var scan: ScanModel?
    @State private var cameras: [CameraInfo] = []
    @State private var live = HostedLive()
    @State private var confirmingStop = false

    /// `embedded`: pushed onto a navigation stack that is there already.
    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    private var service: HostedService { .shared }

    private var running: Bool { service.phase == .running }

    private var on: Bool { service.phase == .running || service.phase == .starting }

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
        GeometryReader { area in
            // beside each other on a wide screen, so the preview stays in sight;
            // one stack for both, so that the form keeps its place across a rotation
            let beside = running && area.size.width > area.size.height
            HStack(spacing: 0) {
                if beside {
                    HostedPreview(live: live)
                        .padding(Theme.Spacing.m)
                        .frame(width: area.size.width * 0.5)
                }
                form(withPreview: running && !beside)
            }
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Hosted Mode")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { cameras = service.cameras }
        .task { await watchStream() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen-hosted")
    }

    private func form(withPreview: Bool) -> some View {
        Form {
            switchSection
            if running { addressSection }
            if running {
                lockSection
                if withPreview {
                    Section("Preview") {
                        HostedPreview(live: live)
                            .aspectRatio(4.0 / 3.0, contentMode: .fit)
                            .listRowInsets(EdgeInsets())
                    }
                }
            }
            interfaceSection
            cameraSection
            if running, live.open { streamSection }
            aboutSection
        }
    }

    // MARK: Sections

    private var switchSection: some View {
        Section {
            LabeledContent("Status") {
                switch service.phase {
                case .off: StatusChip(String(localized: "Off"))
                case .starting: StatusChip(String(localized: "Starting…"), tone: .accent)
                case .running: StatusChip(String(localized: "Serving the camera"), tone: .success)
                case .failed: StatusChip(String(localized: "Not running"), tone: .danger)
                }
            }
            if case .failed(let why) = service.phase {
                Text(verbatim: why)
                    .foregroundStyle(Theme.danger)
            }
            if let message = service.message {
                Label {
                    Text(verbatim: message)
                } icon: {
                    Image(systemName: Tone.warning.symbol).foregroundStyle(Theme.warning)
                }
            }
            if on {
                PrimaryActionButton(String(localized: "Stop"), symbol: "stop.fill") {
                    if service.stopEndsSomething { confirmingStop = true } else { service.stop() }
                }
                .confirmsHostedStop($confirmingStop) { service.stop() }
            } else {
                PrimaryActionButton(String(localized: "Start Serving the Camera"), symbol: "play.fill") { start() }
            }
        } footer: {
            Text("A program on a PC controls this \(DeviceName.current) over the network: it locks the camera, takes stills, films and reads the motion sensors. While this is on, the app's own scan stands still.")
        }
    }

    private var addressSection: some View {
        Section {
            if service.addresses.isEmpty {
                Text("No address yet")
                    .foregroundStyle(.secondary)
            }
            ForEach(service.addresses, id: \.self) { address in
                HostedAddress(url: "http://\(address)")
            }
        } header: {
            Text("Address")
        } footer: {
            Text("Enter this on the PC as the \(DeviceName.current)'s address. Lock the camera, here or from the PC, before a scan.")
        }
    }

    private var interfaceSection: some View {
        Section {
            NavigationLink {
                ListenOnList()
            } label: {
                LabeledContent("Listen on", value: ListenOnList.name(service.listenOn))
            }
            .disabled(on)
        } header: {
            Text("Network")
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Spacing.s) {
                // the warning stays while the mode is on: that is when it matters
                if service.listenOn == .vpn || service.listenOn == .all {
                    Label {
                        Text("Everyone in the VPN can use the camera while the mode is on: there is no password.")
                    } icon: {
                        Image(systemName: Tone.warning.symbol).foregroundStyle(Theme.warning)
                    }
                } else if service.listenOn == .automatic {
                    Text("Automatic uses Wi-Fi, without it the \(DeviceName.current)'s hotspot or a cable.")
                }
                if on {
                    Text("Stop to choose another interface.")
                }
            }
        }
    }

    private var cameraSection: some View {
        Section {
            if cameras.isEmpty {
                Text("No back camera found.")
                    .foregroundStyle(.secondary)
            } else {
                Picker("Camera for the PC", selection: Binding(get: { chosenCamera }, set: { service.cameraId = $0 })) {
                    ForEach(cameras) { camera in
                        Text(verbatim: label(camera)).tag(camera.id)
                    }
                }
                .pickerStyle(.navigationLink)
                .disabled(on)
            }
        } header: {
            Text("Camera")
        } footer: {
            if on { Text("Stop to choose another camera.") }
        }
    }

    private var lockSection: some View {
        Section("Camera Lock") {
            if let state = service.status {
                LabeledContent("Camera", value: stateName(state.state))
                LabeledContent("Lock") {
                    if state.mode != "locked" {
                        StatusChip(String(localized: "Not locked"), symbol: "lock.open")
                    } else if state.settled {
                        StatusChip(String(localized: "Locked and settled"), tone: .success)
                    } else {
                        StatusChip(String(localized: "Locked, not settled"), tone: .warning)
                    }
                }
                if let profile = state.profile {
                    LabeledContent("Profile", value: profileText(profile))
                }
                if !state.settleIssues.isEmpty {
                    LabeledContent("Not yet matching", value: state.settleIssues.map { DisplayText.settleIssue($0) }.joined(separator: ", "))
                }
                if let error = state.lastError {
                    Text(verbatim: DisplayText.reason(error)).foregroundStyle(Theme.danger)
                }
            }
            if let recording = service.recording {
                LabeledContent("Recording") {
                    StatusChip(recording, tone: .danger, symbol: "record.circle")
                }
            }
            if service.busy {
                HStack(spacing: Theme.Spacing.s) {
                    ProgressView()
                    Text("Working on the camera…")
                }
            }
            ActionRow {
                SecondaryActionButton(String(localized: "Lock Focus and Exposure"), symbol: "lock") { service.lockCamera() }
                SecondaryActionButton(String(localized: "Unlock"), symbol: "lock.open") { service.unlockCamera() }
            }
            .disabled(service.busy)
        }
    }

    private var streamSection: some View {
        Section("Live Stream") {
            ForEach(Array(live.lines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.footnote)
                    .monospacedDigit()
            }
            if let cloud = live.cloud {
                // the levels' colours, as the overlay shows them
                CloudView(cloud: cloud, coloring: .own, pointSize: 2.2)
                    .id(live.stream)
                    .frame(height: 220)
                    .listRowInsets(EdgeInsets())
                CloudLevelLegend()
            }
        }
    }

    private var aboutSection: some View {
        Section {
            Label {
                Text("There is no password: anyone who reaches the \(DeviceName.current) on the chosen interface can use the camera. It is not served over the cellular network, except through a VPN you choose.")
            } icon: {
                Image(systemName: "lock.open.trianglebadge.exclamationmark")
                    .foregroundStyle(Theme.warning)
            }
            Label {
                Text("Keep the app open. The screen stays on; in the background the mode pauses and starts again when you return.")
            } icon: {
                Image(systemName: "iphone")
            }
        }
        .font(.footnote)
    }

    // MARK: Actions and texts

    private func start() {
        // a session still open makes `start` refuse, and the scan keeps its camera
        if !OpenSessions.anyOpen { scan?.yieldCamera() }
        service.start()
        if case .failed(let why) = service.phase {
            AccessibilityNotification.Announcement(why).post()
        }
    }

    private var chosenCamera: String {
        cameras.contains { $0.id == service.cameraId } ? service.cameraId : (cameras.first?.id ?? "")
    }

    private func label(_ camera: CameraInfo) -> String {
        var parts: [String] = []
        switch camera.lens {
        case .wide: parts.append(String(localized: "Main camera"))
        case .ultraWide: parts.append(String(localized: "Ultra-wide camera"))
        case .tele: parts.append(String(localized: "Tele camera"))
        }
        if let still = camera.stillSizes.first { parts.append(still.description) }
        parts.append(camera.manualFocus ? String(localized: "autofocus") : String(localized: "fixed focus"))
        if !camera.manualSensor { parts.append(String(localized: "no manual exposure: cannot be locked")) }
        return parts.joined(separator: " · ")
    }

    private func stateName(_ state: String) -> String {
        switch state {
        case "opening": return String(localized: "Opening")
        case "ready": return String(localized: "Ready")
        case "error": return String(localized: "Error")
        case "closed": return String(localized: "Closed")
        default: return state
        }
    }

    private func profileText(_ p: HostedProfile) -> String {
        let time = shown("%.1f", Double(p.exposureNs) / 1e6)
        let torch = p.torch ? String(localized: "torch on") : String(localized: "torch off")
        let focus = p.focusFixed
            ? String(localized: "focus fixed")
            : String(localized: "focus \(shown("%.2f", p.focusDiopters)) D")
        return String(localized: "\(time) ms · ISO \(String(p.iso)) · \(focus) · \(torch)")
    }

    /// The stream's screen is not observable: look at it while this is on screen.
    private func watchStream() async {
        while !Task.isCancelled {
            var next = live
            next.take(service.screen, running: running)
            if next != live { live = next }
            try? await Task.sleep(for: .milliseconds(live.open ? 250 : 500))
        }
    }
}

/// The interfaces to listen on, each with its addresses below.
private struct ListenOnList: View {
    @Environment(\.dismiss) private var dismiss
    @State private var interfaces: [NetworkInterface] = []

    static func name(_ choice: ListenOn) -> String {
        switch choice {
        case .automatic: String(localized: "Automatic")
        case .wifi: String(localized: "Wi-Fi")
        case .hotspot: String(localized: "Personal Hotspot")
        case .wired: String(localized: "Cable (USB, Ethernet)")
        case .vpn: String(localized: "VPN")
        case .all: String(localized: "All interfaces")
        }
    }

    var body: some View {
        List(ListenOn.allCases) { choice in
            row(choice)
        }
        .navigationTitle("Listen On")
        .navigationBarTitleDisplayMode(.inline)
        .task { await watch() }
    }

    private func row(_ choice: ListenOn) -> some View {
        let chosen = choice == HostedService.shared.listenOn
        return Button {
            HostedService.shared.listenOn = choice
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    Text(verbatim: Self.name(choice))
                        .foregroundStyle(.primary)
                    if choice != .all {
                        Text(verbatim: addresses(choice))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Spacer()
                if chosen {
                    Image(systemName: "checkmark")
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private func addresses(_ choice: ListenOn) -> String {
        let ips = LocalAddress.addresses(choice, of: interfaces)
        return ips.isEmpty ? String(localized: "not connected") : ips.joined(separator: ", ")
    }

    /// Networks come and go while the list is open.
    private func watch() async {
        while !Task.isCancelled {
            let now = LocalAddress.interfaces()
            if now != interfaces { interfaces = now }
            try? await Task.sleep(for: .seconds(2))
        }
    }
}
