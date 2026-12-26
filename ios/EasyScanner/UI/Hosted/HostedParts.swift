import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// What the screen last saw of the stream.
struct HostedLive: Equatable {
    var open = false
    var hasResult = false
    var lines: [String] = []
    var cloud: PlyCloud?
    /// Counts streams: each one's first cloud is framed afresh.
    var stream = 0
    var clouds = 0

    /// The cloud is compared by its identity: a new one comes with every change.
    static func == (a: HostedLive, b: HostedLive) -> Bool {
        a.open == b.open && a.hasResult == b.hasResult && a.lines == b.lines && a.cloud?.id == b.cloud?.id && a.stream == b.stream
    }

    mutating func take(_ screen: StreamScreen, running: Bool) {
        let now = screen.now
        let isOpen = running && now.open
        if isOpen && !open { stream += 1 }
        let lines = isOpen ? screen.lines() : []
        let hasResult = isOpen && now.resultCount > 0
        if open != isOpen { open = isOpen }
        if self.lines != lines { self.lines = lines }
        if self.hasResult != hasResult { self.hasResult = hasResult }
        if !isOpen || now.cloudCount == 0 {
            cloud = nil
            clouds = 0
        } else if now.cloudCount != clouds {
            clouds = now.cloudCount
            cloud = PlyCloud(xyz: now.cloudXYZ, levels: now.cloudLevels)
        }
    }
}

/// The camera picture, with a stream's results drawn over it as on the scan screen.
struct HostedPreview: View {
    let live: HostedLive

    var body: some View {
        let screen = HostedService.shared.screen
        ZStack {
            Color.black
            CameraPreview(session: HostedService.shared.session)
            if live.hasResult {
                OverlayView(result: { screen.now.result }, drawn: { screen.drawn($0) })
                    .accessibilityHidden(true)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
    }
}

/// The address to type into the PC, large, with copy and a QR code.
struct HostedAddress: View {
    let url: String
    @State var copied = false
    @State var showingCode = false

    var body: some View {
        Text(verbatim: url)
            .font(.title2.monospaced().weight(.semibold))
            // one line, so that it can be read off and typed in one go
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        Button {
            UIPasteboard.general.string = url
            copied = true
            AccessibilityNotification.Announcement(String(localized: "Address copied")).post()
        } label: {
            Label(copied ? String(localized: "Copied") : String(localized: "Copy Address"),
                  systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .onChange(of: url) { _, _ in copied = false }
        DisclosureGroup("QR Code", isExpanded: $showingCode) {
            if let code = Self.code(url) {
                Image(uiImage: code)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 200)
                    .padding(Theme.Spacing.m)
                    // a scanner needs dark on light in either appearance
                    .background(Color.white, in: RoundedRectangle(cornerRadius: Theme.Radius.s))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(Text("QR code of the address"))
            }
        }
    }

    private static func code(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let small = filter.outputImage else { return nil }
        let large = small.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let image = CIContext().createCGImage(large, from: large.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

extension HostedService {
    /// Stopping ends what the PC is doing: its recording or its stream.
    var stopEndsSomething: Bool { recording != nil || (phase == .running && screen.now.open) }
}

extension View {
    /// The question before a stop that ends what the PC is doing, at the button that asks it.
    func confirmsHostedStop(_ asked: Binding<Bool>, stop: @escaping () -> Void) -> some View {
        confirmationDialog("Stop Hosted Mode?", isPresented: asked, titleVisibility: .visible) {
            Button("Stop", role: .destructive, action: stop)
        } message: {
            Text("The PC's recording or stream ends.")
        }
    }
}
