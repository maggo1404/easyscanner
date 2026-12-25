import MetalKit
import SwiftUI
import UIKit
import simd

/// `height`: `HeightRamp` over the cloud's Z range. `own`: the cloud's own
/// colours (a PLY's RGB, a live cloud's confirmation levels).
enum CloudColoring: String, CaseIterable, Hashable {
    case height, own
}

/// A point cloud to turn: Z up. One finger orbits, a pinch zooms, two fingers
/// pan, a double tap or the reset button frames it again. A cloud that
/// replaces the one shown keeps the view; give the view an `.id` of the scan
/// to frame each scan afresh. Draws only when something changes.
struct CloudView: UIViewRepresentable {
    private let cloud: PlyCloud
    private let coloring: CloudColoring
    private let pointSize: CGFloat

    /// `pointSize` is the dot's diameter in points.
    init(cloud: PlyCloud, coloring: CloudColoring, pointSize: CGFloat) {
        self.cloud = cloud
        self.coloring = coloring
        self.pointSize = pointSize
    }

    func makeUIView(context: Context) -> CloudContainerView {
        let v = CloudContainerView()
        v.metal.show(cloud, coloring: coloring, pointSize: pointSize)
        return v
    }

    func updateUIView(_ v: CloudContainerView, context: Context) {
        v.metal.show(cloud, coloring: coloring, pointSize: pointSize)
    }
}

/// Where the viewer looks from: an orbit around `target`, Z up.
struct OrbitCamera {
    var yaw: Float = -0.9
    var pitch: Float = 0.6
    var distance: Float = 3.2
    var target = SIMD3<Float>(0, 0, 0)
    private var radius: Float = 1

    mutating func reset(centre: SIMD3<Float>, radius r: Float) {
        radius = r
        target = centre
        yaw = -0.9
        pitch = 0.6
        distance = r * 3.2
    }

    /// A cloud of another size under the same view: the zoom limits follow it.
    mutating func resize(radius r: Float) {
        radius = r
        zoom(1)
    }

    /// `dx`, `dy` as shares of the view's width and height.
    mutating func orbit(dx: Float, dy: Float) {
        yaw -= dx * 4
        pitch = min(max(pitch + dy * 3, -1.5), 1.5)
    }

    mutating func zoom(_ factor: Float) {
        guard factor.isFinite, factor > 0 else { return }
        distance = min(max(distance / factor, radius * 0.05), radius * 20)
    }

    /// Moves the orbit centre in the view plane; `dx`, `dy` in view heights.
    mutating func pan(dx: Float, dy: Float) {
        let k = distance * 0.8
        let right = SIMD3<Float>(-sin(yaw), cos(yaw), 0)
        let up = SIMD3<Float>(-cos(yaw) * sin(pitch), -sin(yaw) * sin(pitch), cos(pitch))
        target -= (right * dx - up * dy) * k
    }

    func viewProjection(aspect: Float) -> simd_float4x4 {
        let eye = target + distance * SIMD3<Float>(cos(pitch) * cos(yaw), cos(pitch) * sin(yaw), sin(pitch))
        let z = simd_normalize(eye - target)
        let x = simd_normalize(simd_cross(SIMD3<Float>(0, 0, 1), z))
        let y = simd_cross(z, x)
        let view = simd_float4x4(columns: (
            SIMD4<Float>(x.x, y.x, z.x, 0),
            SIMD4<Float>(x.y, y.y, z.y, 0),
            SIMD4<Float>(x.z, y.z, z.z, 0),
            SIMD4<Float>(-simd_dot(x, eye), -simd_dot(y, eye), -simd_dot(z, eye), 1)))

        // 45 degrees across the shorter side, so a portrait view cuts nothing off
        let f = 1 / tan(Float.pi / 8)
        let a = max(aspect, 0.01)
        let xs = a < 1 ? f : f / a
        let ys = a < 1 ? f * a : f
        let near = distance * 0.01
        let far = distance + radius * 40
        let zs = far / (near - far)
        let proj = simd_float4x4(columns: (
            SIMD4<Float>(xs, 0, 0, 0),
            SIMD4<Float>(0, ys, 0, 0),
            SIMD4<Float>(0, 0, zs, -1),
            SIMD4<Float>(0, 0, zs * near, 0)))
        return proj * view
    }
}

/// Matches `CloudUniforms` in CloudShaders.metal.
struct CloudUniforms {
    var mvp: simd_float4x4
    var pointSize: Float
}

/// The GPU side of the viewer and of the thumbnails.
final class CloudRenderer {
    static let shared = CloudRenderer()
    static let colorFormat = MTLPixelFormat.bgra8Unorm
    static let depthFormat = MTLPixelFormat.depth32Float

    let device: MTLDevice
    let queue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private let depth: MTLDepthStencilState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary() else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "cloudVertex")
        d.fragmentFunction = library.makeFunction(name: "cloudFragment")
        d.colorAttachments[0].pixelFormat = CloudRenderer.colorFormat
        d.depthAttachmentPixelFormat = CloudRenderer.depthFormat
        let z = MTLDepthStencilDescriptor()
        z.depthCompareFunction = .less
        z.isDepthWriteEnabled = true
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: d),
              let depth = device.makeDepthStencilState(descriptor: z) else { return nil }
        self.device = device
        self.queue = queue
        self.pipeline = pipeline
        self.depth = depth
    }

    func buffer<T>(_ values: [T]) -> MTLBuffer? {
        if values.isEmpty { return nil }
        return values.withUnsafeBytes { raw -> MTLBuffer? in
            guard let base = raw.baseAddress else { return nil }
            return device.makeBuffer(bytes: base, length: raw.count, options: .storageModeShared)
        }
    }

    func encode(_ encoder: MTLRenderCommandEncoder, positions: MTLBuffer, colors: MTLBuffer, count: Int, uniforms: CloudUniforms) {
        var u = uniforms
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setVertexBuffer(positions, offset: 0, index: 0)
        encoder.setVertexBuffer(colors, offset: 0, index: 1)
        encoder.setVertexBytes(&u, length: MemoryLayout<CloudUniforms>.stride, index: 2)
        encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: count)
    }

    /// The framed cloud as a picture, coloured by height.
    func snapshot(of cloud: PlyCloud, width: Int, height: Int, pointPixels: Float, dark: Bool) -> CGImage? {
        guard cloud.count > 0, width > 0, height > 0, let positions = buffer(cloud.positions),
              let colors = buffer(HeightRamp.colours(cloud.positions, HeightRamp.range(cloud.positions), onLight: !dark))
        else { return nil }

        let target = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: CloudRenderer.colorFormat, width: width, height: height, mipmapped: false)
        target.usage = .renderTarget
        target.storageMode = .private
        let z = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: CloudRenderer.depthFormat, width: width, height: height, mipmapped: false)
        z.usage = .renderTarget
        z.storageMode = .private
        let rowBytes = ((width * 4 + 255) / 256) * 256
        guard let colorTexture = device.makeTexture(descriptor: target), let depthTexture = device.makeTexture(descriptor: z),
              let out = device.makeBuffer(length: rowBytes * height, options: .storageModeShared),
              let commands = queue.makeCommandBuffer() else { return nil }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = colorTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let grey = dark ? 8.0 / 255 : 242.0 / 255
        pass.colorAttachments[0].clearColor = MTLClearColor(red: grey, green: grey, blue: grey, alpha: 1)
        pass.depthAttachment.texture = depthTexture
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1

        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        var camera = OrbitCamera()
        camera.reset(centre: cloud.centre, radius: cloud.radius)
        let uniforms = CloudUniforms(mvp: camera.viewProjection(aspect: Float(width) / Float(height)), pointSize: pointPixels)
        encode(encoder, positions: positions, colors: colors, count: cloud.count, uniforms: uniforms)
        encoder.endEncoding()

        guard let blit = commands.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: colorTexture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: out, destinationOffset: 0, destinationBytesPerRow: rowBytes, destinationBytesPerImage: rowBytes * height)
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed else { return nil }

        let data = Data(bytes: out.contents(), count: rowBytes * height)
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let provider = CGDataProvider(data: data as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: rowBytes,
                       space: space, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// A picture of the cloud for a library cell, rendered off screen and off the
/// main thread. Dark by default, like a photo among photos in either appearance.
func thumbnail(of cloud: PlyCloud, size: CGSize, scale: CGFloat, dark: Bool = true) async -> UIImage? {
    let s = max(scale, 1)
    let width = Int(min(max((size.width * s).rounded(), 0), 2048))
    let height = Int(min(max((size.height * s).rounded(), 0), 2048))
    return await withCheckedContinuation { (done: CheckedContinuation<UIImage?, Never>) in
        DispatchQueue.global(qos: .utility).async {
            let image = CloudRenderer.shared?.snapshot(of: cloud, width: width, height: height, pointPixels: Float(1.5 * s), dark: dark)
            done.resume(returning: image.map { UIImage(cgImage: $0, scale: s, orientation: .up) })
        }
    }
}

/// The cloud with its reset button, which appears once the view was moved:
/// the visible twin of the double tap.
final class CloudContainerView: UIView {
    let metal = CloudMetalView()
    private let resetButton = UIButton(configuration: .glass())

    override init(frame: CGRect) {
        super.init(frame: frame)
        metal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metal)

        resetButton.configuration?.image = UIImage(systemName: "arrow.counterclockwise")
        resetButton.accessibilityLabel = String(localized: "Reset view")
        resetButton.translatesAutoresizingMaskIntoConstraints = false
        resetButton.isHidden = true
        resetButton.addAction(UIAction { [weak self] _ in self?.metal.resetView() }, for: .primaryActionTriggered)
        addSubview(resetButton)

        NSLayoutConstraint.activate([
            metal.leadingAnchor.constraint(equalTo: leadingAnchor),
            metal.trailingAnchor.constraint(equalTo: trailingAnchor),
            metal.topAnchor.constraint(equalTo: topAnchor),
            metal.bottomAnchor.constraint(equalTo: bottomAnchor),
            resetButton.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -12),
            resetButton.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -12),
            resetButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            resetButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        metal.onMoved = { [weak self] moved in self?.resetButton.isHidden = !moved }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

final class CloudMetalView: MTKView, MTKViewDelegate, UIGestureRecognizerDelegate {
    var onMoved: ((Bool) -> Void)?

    private var cloud: PlyCloud?
    private var coloring = CloudColoring.height
    private var dotSize: CGFloat = 2.2
    private var camera = OrbitCamera()
    private var framed = false
    private var positions: MTLBuffer?
    private var colors: MTLBuffer?
    private var count = 0
    private var zRange = HeightRamp.ZRange(lo: 0, hi: 1)
    private var pinch: UIPinchGestureRecognizer?
    private var twoFingers: UIPanGestureRecognizer?

    init() {
        super.init(frame: .zero, device: CloudRenderer.shared?.device)
        colorPixelFormat = CloudRenderer.colorFormat
        depthStencilPixelFormat = CloudRenderer.depthFormat
        clearDepth = 1
        isPaused = true
        enableSetNeedsDisplay = true
        isMultipleTouchEnabled = true
        delegate = self
        setUpGestures()
        setUpAccessibility()
        applyAppearance()
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (view: CloudMetalView, _: UITraitCollection) in
            view.applyAppearance()
            view.uploadColors()
            view.setNeedsDisplay()
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var isLight: Bool { traitCollection.userInterfaceStyle != .dark }

    func show(_ next: PlyCloud, coloring nextColoring: CloudColoring, pointSize: CGFloat) {
        let newCloud = cloud?.id != next.id
        if !newCloud && nextColoring == coloring && pointSize == dotSize { return }
        let recolour = newCloud || nextColoring != coloring
        cloud = next
        coloring = nextColoring
        dotSize = pointSize
        if newCloud {
            positions = CloudRenderer.shared?.buffer(next.positions)
            count = next.count
            zRange = HeightRamp.range(next.positions)
            if !framed && next.count > 0 {
                camera.reset(centre: next.centre, radius: next.radius)
                framed = true
            } else {
                camera.resize(radius: next.radius)
            }
        }
        if recolour { uploadColors() }
        describe()
        setNeedsDisplay()
    }

    private var usesOwnColours: Bool { coloring == .own && cloud?.colors != nil }

    private func uploadColors() {
        guard let cloud, let renderer = CloudRenderer.shared else { return }
        if usesOwnColours, var own = cloud.colors {
            // the brand's level colours are too pale for a light canvas
            if isLight, let levels = cloud.levels {
                let palette: [SIMD4<UInt8>] = [
                    SIMD4<UInt8>(0x6E, 0x6E, 0x73, 255), SIMD4<UInt8>(0xA8, 0x50, 0x00, 255),
                    SIMD4<UInt8>(0x4F, 0x7A, 0x00, 255), SIMD4<UInt8>(0x13, 0x7A, 0x2A, 255),
                ]
                own = levels.map { palette[Int(min($0, 3))] }
            }
            colors = renderer.buffer(own)
        } else {
            colors = renderer.buffer(HeightRamp.colours(cloud.positions, zRange, onLight: isLight))
        }
    }

    private func applyAppearance() {
        let c = UIColor(Theme.canvas).resolvedColor(with: traitCollection)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        clearColor = MTLClearColor(red: Double(r), green: Double(g), blue: Double(b), alpha: 1)
        backgroundColor = c
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        setNeedsDisplay()
    }

    func draw(in view: MTKView) {
        guard let renderer = CloudRenderer.shared, let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let commands = renderer.queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let positions, let colors, count > 0, drawableSize.height > 0 {
            let aspect = Float(drawableSize.width / drawableSize.height)
            let pixels = Float(min(max(dotSize * contentScaleFactor, 1), 500))
            let uniforms = CloudUniforms(mvp: camera.viewProjection(aspect: aspect), pointSize: pixels)
            renderer.encode(encoder, positions: positions, colors: colors, count: count, uniforms: uniforms)
        }
        encoder.endEncoding()
        commands.present(drawable)
        commands.commit()
    }

    // MARK: - Moving

    private func moved() {
        onMoved?(true)
        setNeedsDisplay()
    }

    func resetView() {
        if let cloud { camera.reset(centre: cloud.centre, radius: cloud.radius) }
        onMoved?(false)
        setNeedsDisplay()
    }

    private func setUpGestures() {
        let orbit = UIPanGestureRecognizer(target: self, action: #selector(orbitChanged(_:)))
        orbit.maximumNumberOfTouches = 1
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panChanged(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.delegate = self
        let zoom = UIPinchGestureRecognizer(target: self, action: #selector(pinchChanged(_:)))
        zoom.delegate = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(orbit)
        addGestureRecognizer(pan)
        addGestureRecognizer(zoom)
        addGestureRecognizer(tap)
        twoFingers = pan
        pinch = zoom
    }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        (g === pinch && other === twoFingers) || (g === twoFingers && other === pinch)
    }

    /// The finger's way since the last call.
    private func step(_ g: UIPanGestureRecognizer) -> CGPoint {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        return t
    }

    @objc private func orbitChanged(_ g: UIPanGestureRecognizer) {
        let t = step(g)
        guard bounds.width > 0, bounds.height > 0 else { return }
        camera.orbit(dx: Float(t.x / bounds.width), dy: Float(t.y / bounds.height))
        moved()
    }

    @objc private func panChanged(_ g: UIPanGestureRecognizer) {
        let t = step(g)
        guard bounds.height > 0 else { return }
        camera.pan(dx: Float(t.x / bounds.height), dy: Float(t.y / bounds.height))
        moved()
    }

    @objc private func pinchChanged(_ g: UIPinchGestureRecognizer) {
        camera.zoom(Float(g.scale))
        g.scale = 1
        moved()
    }

    @objc private func doubleTapped() { resetView() }

    // MARK: - Accessibility

    private func setUpAccessibility() {
        isAccessibilityElement = true
        accessibilityTraits = .image
        accessibilityLabel = String(localized: "3D point cloud")
        accessibilityHint = String(localized: "Use the actions to turn and zoom")
        accessibilityCustomActions = [
            turnAction(String(localized: "Rotate left")) { $0.orbit(dx: -0.125, dy: 0) },
            turnAction(String(localized: "Rotate right")) { $0.orbit(dx: 0.125, dy: 0) },
            turnAction(String(localized: "Tilt up")) { $0.orbit(dx: 0, dy: 0.1) },
            turnAction(String(localized: "Tilt down")) { $0.orbit(dx: 0, dy: -0.1) },
            turnAction(String(localized: "Zoom in")) { $0.zoom(1.4) },
            turnAction(String(localized: "Zoom out")) { $0.zoom(1 / 1.4) },
            UIAccessibilityCustomAction(name: String(localized: "Reset view")) { [weak self] _ in
                self?.resetView()
                return true
            },
        ]
    }

    private func turnAction(_ name: String, _ change: @escaping (inout OrbitCamera) -> Void) -> UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: name) { [weak self] _ in
            guard let self else { return false }
            change(&self.camera)
            self.moved()
            return true
        }
    }

    private func describe() {
        guard let cloud else { return }
        let points = String(localized: "\(cloud.total) points")
        if usesOwnColours {
            let how = cloud.levels != nil ? String(localized: "coloured by confirmation level") : String(localized: "in its own colours")
            accessibilityValue = "\(points), \(how)"
        } else {
            let how = String(localized: "coloured by height from \(Int(zRange.lo.rounded())) to \(Int(zRange.hi.rounded())) millimetres")
            accessibilityValue = "\(points), \(how)"
        }
    }
}
