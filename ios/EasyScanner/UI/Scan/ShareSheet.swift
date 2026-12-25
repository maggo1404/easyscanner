import SwiftUI
import UIKit

/// The system share sheet for files that exist only once an action has written
/// them (`ShareLink` needs them when the button is drawn).
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
