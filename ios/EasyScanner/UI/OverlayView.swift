import MetalKit
import SwiftUI
import UIKit
import simd

/// Draws the newest result's layers over the camera preview. Layers are in
/// frame pixels in sensor orientation; the frame's floats go to the GPU as
/// they are, and each dot or line is one instance there. `drawn` is called
/// once for every result that reached the screen.
struct OverlayView: UIViewRepresentable {
    private let result: () -> FrameResult?
    private let drawn: (FrameResult) -> Void

    init(result: @escaping () -> FrameResult?, drawn: @escaping (FrameResult) -> Void) {
        self.result = result
        self.drawn = drawn
    }

    func makeUIView(context: Context) -> OverlayMetalView {
        let v = OverlayMetalView()
        v.result = result
        v.drawn = drawn
        return v
    }

    func updateUIView(_ v: OverlayMetalView, context: Context) {
        v.result = result
        v.drawn = drawn
    }

    static func dismantleUIView(_ v: OverlayMetalView, coordinator: ()) {
        v.isPaused = true
        v.result = nil
        v.drawn = nil
    }
}

/// How one kind of layer looks. The camera picture sets the background, so
/// these colours are fixed and do not follow the appearance.
struct OverlayStyle {
    /// Stroke width or dot diameter, in points.
    let width: Float
    let color: SIMD4<Float>
    /// Cloud dots get a dark rim, so each level keeps its colour over a
    /// bright, grey or same-coloured picture alike.
    var halo = false

    private static func rgb(_ r: Int, _ g: Int, _ b: Int, _ a: Int = 255) -> SIMD4<Float> {
        SIMD4<Float>(Float(r), Float(g), Float(b), Float(a)) / 255
    }

    /// `distinct`: Differentiate Without Color, which sets the cloud's levels
    /// apart by size.
    static func of(_ kind: LayerKind, distinct: Bool) -> OverlayStyle {
        switch kind {
        case .corners: return OverlayStyle(width: 5, color: rgb(255, 167, 70))
        case .rings: return OverlayStyle(width: 9, color: rgb(64, 230, 64))
        case .grid: return OverlayStyle(width: 1, color: rgb(255, 255, 255, 90))
        case .outline: return OverlayStyle(width: 1.5, color: rgb(250, 250, 250, 220))
        case .axisX: return OverlayStyle(width: 3, color: rgb(255, 64, 64))
        case .axisY: return OverlayStyle(width: 3, color: rgb(64, 230, 64))
        case .axisZ: return OverlayStyle(width: 3, color: rgb(64, 120, 255))
        case .volume: return OverlayStyle(width: 1, color: rgb(60, 110, 120, 150))
        case .cloud: return OverlayStyle(width: 2, color: rgb(170, 210, 190))
        case .laserRaw: return OverlayStyle(width: 3, color: rgb(255, 0, 255))
        case .laserIn: return OverlayStyle(width: 3, color: rgb(255, 255, 0))
        case .laserOut: return OverlayStyle(width: 3, color: rgb(120, 120, 120))
        case .laserFit: return OverlayStyle(width: 2, color: rgb(255, 165, 0))
        // held back by the scan gates: red for a whole frame, cyan for single points
        case .laserFrameGated: return OverlayStyle(width: 3, color: rgb(255, 60, 60))
        case .laserPointGated: return OverlayStyle(width: 3, color: rgb(0, 200, 255))
        case .cloudL0: return OverlayStyle(width: 2.5, color: rgb(0x8C, 0x8C, 0x8C), halo: true)
        case .cloudL1: return OverlayStyle(width: distinct ? 3.5 : 3, color: rgb(0xF5, 0x93, 0x00), halo: true)
        case .cloudL2: return OverlayStyle(width: distinct ? 4.5 : 3, color: rgb(0xAB, 0xD6, 0x4D), halo: true)
        case .cloudL3: return OverlayStyle(width: distinct ? 5.5 : 3.5, color: rgb(0x31, 0xAA, 0x40), halo: true)
        }
    }
}

/// Matches `OverlayUniforms` in CloudShaders.metal.
struct OverlayUniforms {
    var ax: SIMD2<Float>
    var ay: SIMD2<Float>
    var t: SIMD2<Float>
    var view: SIMD2<Float>
    var color: SIMD4<Float>
    var halfWidth: Float
    var feather: Float
    var stride: UInt32
    var first: UInt32
}

final class OverlayMetalView: MTKView, MTKViewDelegate {
    var result: (() -> FrameResult?)?
    var drawn: ((FrameResult) -> Void)?

    private static let inFlight = 3
    private var queue: MTLCommandQueue?
    private var pipeline: MTLRenderPipelineState?
    private var buffers: [MTLBuffer?] = Array(repeating: nil, count: OverlayMetalView.inFlight)
    private var slot = 0
    private let free = DispatchSemaphore(value: OverlayMetalView.inFlight)

    private var lastResult: FrameResult?
    private var lastRotation = -1
    private var lastSize = CGSize.zero

    init() {
        super.init(frame: .zero, device: MTLCreateSystemDefaultDevice())
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        isOpaque = false
        backgroundColor = .clear
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        preferredFramesPerSecond = 60
        enableSetNeedsDisplay = false
        isPaused = false
        makePipeline()
        delegate = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func makePipeline() {
        guard let device, let library = device.makeDefaultLibrary() else { return }
        queue = device.makeCommandQueue()
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "overlayVertex")
        d.fragmentFunction = library.makeFunction(name: "overlayFragment")
        let c = d.colorAttachments[0]
        c?.pixelFormat = .bgra8Unorm
        c?.isBlendingEnabled = true
        c?.sourceRGBBlendFactor = .one
        c?.sourceAlphaBlendFactor = .one
        c?.destinationRGBBlendFactor = .oneMinusSourceAlpha
        c?.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        pipeline = try? device.makeRenderPipelineState(descriptor: d)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lastRotation = -1
    }

    func draw(in view: MTKView) {
        let r = result?()
        let rotation = PreviewRotation.degrees(in: window)
        let size = bounds.size
        // nothing new: the last picture stays on screen
        if r === lastResult && rotation == lastRotation && size == lastSize { return }
        guard let queue, let pipeline, let device, size.width > 0, size.height > 0 else { return }
        guard free.wait(timeout: .now()) == .success else { return }
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else {
            free.signal()
            return
        }
        if let r, let buffer = upload(r, device: device) {
            encoder.setRenderPipelineState(pipeline)
            encode(r, buffer: buffer, rotation: rotation, size: size, into: encoder)
        }
        encoder.endEncoding()
        let free = self.free
        commands.addCompletedHandler { _ in free.signal() }
        commands.present(drawable)
        commands.commit()
        let isNew = r !== lastResult
        lastResult = r
        lastRotation = rotation
        lastSize = size
        if isNew, let r { drawn?(r) }
    }

    private func upload(_ r: FrameResult, device: MTLDevice) -> MTLBuffer? {
        let bytes = r.data.count * MemoryLayout<Float>.stride
        guard bytes > 0 else { return nil }
        slot = (slot + 1) % Self.inFlight
        if (buffers[slot]?.length ?? 0) < bytes {
            buffers[slot] = device.makeBuffer(length: max(bytes * 2, 1 << 16), options: .storageModeShared)
        }
        guard let buffer = buffers[slot] else { return nil }
        r.data.withUnsafeBytes { raw in
            if let base = raw.baseAddress { buffer.contents().copyMemory(from: base, byteCount: raw.count) }
        }
        return buffer
    }

    private func encode(_ r: FrameResult, buffer: MTLBuffer, rotation: Int, size: CGSize, into encoder: MTLRenderCommandEncoder) {
        guard r.data.count >= H.count else { return }
        let fw = r[H.frameW]
        let fh = r[H.frameH]
        guard fw.isFinite, fh.isFinite, fw > 0, fh > 0 else { return }
        let m = PreviewGeometry.transform(frame: CGSize(width: CGFloat(fw), height: CGFloat(fh)), rotation: rotation, view: size)
        let distinct = UIAccessibility.shouldDifferentiateWithoutColor
        let boost: Float = traitCollection.accessibilityContrast == .high ? 1.4 : 1
        var u = OverlayUniforms(
            ax: SIMD2<Float>(Float(m.a), Float(m.b)),
            ay: SIMD2<Float>(Float(m.c), Float(m.d)),
            t: SIMD2<Float>(Float(m.tx), Float(m.ty)),
            view: SIMD2<Float>(Float(size.width), Float(size.height)),
            color: SIMD4<Float>(0, 0, 0, 0),
            halfWidth: 0,
            feather: Float(1 / max(contentScaleFactor, 1)),
            stride: 0,
            first: 0)
        encoder.setVertexBuffer(buffer, offset: 0, index: 0)
        for layer in r.layers {
            guard let kind = layer.kind, layer.stride == 2 || layer.stride == 4, layer.count > 0 else { continue }
            let style = OverlayStyle.of(kind, distinct: distinct)
            u.stride = UInt32(layer.stride)
            u.first = UInt32(layer.offset)
            if style.halo {
                u.color = SIMD4<Float>(0, 0, 0, 150.0 / 255)
                u.halfWidth = (style.width * boost + 2) / 2
                instances(layer.count, &u, encoder)
            }
            u.color = style.color
            u.halfWidth = style.width * boost / 2
            instances(layer.count, &u, encoder)
        }
    }

    private func instances(_ count: Int, _ u: inout OverlayUniforms, _ encoder: MTLRenderCommandEncoder) {
        let length = MemoryLayout<OverlayUniforms>.stride
        encoder.setVertexBytes(&u, length: length, index: 1)
        encoder.setFragmentBytes(&u, length: length, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
    }
}
