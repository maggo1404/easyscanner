import AVFoundation
import SwiftUI
import UIKit

/// How the camera picture sits on the screen. The preview, the analysis frames
/// and the overlay layers are all in sensor orientation; these are the turns
/// and the scale between them and the view, shared by preview and overlay.
enum PreviewGeometry {
    /// Degrees clockwise that turn a back camera's sensor frame upright in an
    /// interface of this orientation.
    static func angle(for orientation: UIInterfaceOrientation) -> Int {
        switch orientation {
        case .landscapeRight: return 0
        case .landscapeLeft: return 180
        case .portraitUpsideDown: return 270
        default: return 90
        }
    }

    /// 0, 90, 180 or 270: the quarter turn nearest to `degrees`.
    static func normalized(_ degrees: Int) -> Int {
        let d = ((degrees % 360) + 360) % 360
        return ((d + 45) / 90 % 4) * 90
    }

    /// Where the turned frame lies, aspect-fit and centred, in a view of this size.
    static func fit(frame: CGSize, rotation: Int, in view: CGSize) -> CGRect {
        let turned = normalized(rotation) % 180 == 0 ? frame : CGSize(width: frame.height, height: frame.width)
        guard turned.width > 0, turned.height > 0 else { return .zero }
        let s = min(view.width / turned.width, view.height / turned.height)
        let w = turned.width * s
        let h = turned.height * s
        return CGRect(x: (view.width - w) / 2, y: (view.height - h) / 2, width: w, height: h)
    }

    /// Frame pixels (sensor orientation) to view points.
    static func transform(frame: CGSize, rotation: Int, view: CGSize) -> CGAffineTransform {
        let rot = normalized(rotation)
        let r = fit(frame: frame, rotation: rot, in: view)
        let turnedWidth = rot % 180 == 0 ? frame.width : frame.height
        guard turnedWidth > 0 else { return .identity }
        let s = r.width / turnedWidth
        let ox = r.minX
        let oy = r.minY
        switch rot {
        case 90: return CGAffineTransform(a: 0, b: s, c: -s, d: 0, tx: ox + s * frame.height, ty: oy)
        case 180: return CGAffineTransform(a: -s, b: 0, c: 0, d: -s, tx: ox + s * frame.width, ty: oy + s * frame.height)
        case 270: return CGAffineTransform(a: 0, b: -s, c: s, d: 0, tx: ox, ty: oy + s * frame.width)
        default: return CGAffineTransform(a: s, b: 0, c: 0, d: s, tx: ox, ty: oy)
        }
    }
}

/// The turn the preview on screen applies, so that the overlay applies the same.
@MainActor
enum PreviewRotation {
    fileprivate(set) static var applied: Int?
    fileprivate static weak var owner: UIView?

    static func degrees(in window: UIWindow?) -> Int {
        if let applied { return applied }
        let orientation = window?.windowScene?.effectiveGeometry.interfaceOrientation ?? .portrait
        return PreviewGeometry.angle(for: orientation)
    }
}

/// The camera picture, aspect-fit. In the simulator it shows the camera's
/// synthetic demo picture.
struct CameraPreview: UIViewRepresentable {
    private let session: AVCaptureSession?
    private let demo: () -> CGImage?

    init(camera: CameraController) {
        session = camera.session
#if targetEnvironment(simulator)
        demo = { camera.demoImage }
#else
        demo = { nil }
#endif
    }

    /// For a session without a controller (the hosted camera).
    init(session: AVCaptureSession?, demo: @escaping () -> CGImage? = { nil }) {
        self.session = session
        self.demo = demo
    }

    func makeUIView(context: Context) -> CameraPreviewView {
        let v = CameraPreviewView()
        v.set(session: session, demo: demo)
        return v
    }

    func updateUIView(_ v: CameraPreviewView, context: Context) {
        v.set(session: session, demo: demo)
    }
}

final class CameraPreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    private var previewLayer: AVCaptureVideoPreviewLayer? { layer as? AVCaptureVideoPreviewLayer }
    private var demo: () -> CGImage? = { nil }
    private var link: CADisplayLink?
    private var coordinator: AVCaptureDevice.RotationCoordinator?
#if targetEnvironment(simulator)
    private let demoLayer = CALayer()
#endif

    override init(frame: CGRect) {
        super.init(frame: frame)
        previewLayer?.videoGravity = .resizeAspect
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "Camera picture")
        accessibilityTraits = .image
#if targetEnvironment(simulator)
        layer.addSublayer(demoLayer)
#endif
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func set(session: AVCaptureSession?, demo: @escaping () -> CGImage?) {
        self.demo = demo
        if previewLayer?.session !== session {
            previewLayer?.session = session
            coordinator = nil
        }
        refresh()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else {
            if PreviewRotation.owner === self { PreviewRotation.applied = nil }
            return
        }
        // the session gets its camera on another queue, and the rotation and
        // the demo picture change without telling: look a few times a second
        let l = CADisplayLink(target: self, selector: #selector(tick))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 8, maximum: 15, preferred: 10)
        l.add(to: .main, forMode: .common)
        link = l
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        refresh()
    }

    @objc private func tick() { refresh() }

    private func refresh() {
        guard window != nil else { return }
        let rotation = applyRotation()
#if targetEnvironment(simulator)
        showDemo(rotation)
#else
        _ = rotation
#endif
    }

    /// Turns the preview's connection and publishes the turn for the overlay.
    private func applyRotation() -> Int {
        let device = previewLayer?.session?.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device }.first
        guard let device else {
            coordinator = nil
            if PreviewRotation.owner === self { PreviewRotation.applied = nil }
            return PreviewRotation.degrees(in: window)
        }
        if coordinator?.device !== device {
            coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        }
        guard let angle = coordinator?.videoRotationAngleForHorizonLevelPreview else {
            return PreviewRotation.degrees(in: window)
        }
        if let c = previewLayer?.connection, c.isVideoRotationAngleSupported(angle), c.videoRotationAngle != angle {
            c.videoRotationAngle = angle
        }
        let degrees = PreviewGeometry.normalized(Int(angle.rounded()))
        PreviewRotation.applied = degrees
        PreviewRotation.owner = self
        return degrees
    }

#if targetEnvironment(simulator)
    private func showDemo(_ rotation: Int) {
        let image = demo()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        demoLayer.contents = image
        if let image {
            let size = CGSize(width: image.width, height: image.height)
            let r = PreviewGeometry.fit(frame: size, rotation: rotation, in: bounds.size)
            let flat = rotation % 180 == 0
            demoLayer.bounds = CGRect(x: 0, y: 0, width: flat ? r.width : r.height, height: flat ? r.height : r.width)
            demoLayer.position = CGPoint(x: r.midX, y: r.midY)
            demoLayer.transform = CATransform3DMakeRotation(CGFloat(rotation) * .pi / 180, 0, 0, 1)
        }
        CATransaction.commit()
    }
#endif
}
