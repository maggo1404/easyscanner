import XCTest
import simd
@testable import EasyScanner

final class CloudTests: XCTestCase {
    private let header = """
        ply
        format binary_little_endian 1.0
        element vertex 2
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header

        """

    /// The engine's layout: three floats and three bytes a point.
    private func binary(_ header: String, _ points: [(SIMD3<Float>, [UInt8])]) -> Data {
        var d = Data(header.utf8)
        for (p, c) in points {
            for v in [p.x, p.y, p.z] {
                withUnsafeBytes(of: v.bitPattern.littleEndian) { d.append(contentsOf: $0) }
            }
            d.append(contentsOf: c)
        }
        return d
    }

    private var two: [(SIMD3<Float>, [UInt8])] {
        [(SIMD3<Float>(1, 2, 3), [10, 20, 30]), (SIMD3<Float>(-1.5, 0, 9.25), [255, 0, 1])]
    }

    func testReadsTheEnginesFormat() throws {
        let c = try PlyCloud.parse(binary(header, two), maxPoints: 100)
        XCTAssertEqual(c.total, 2)
        XCTAssertEqual(c.positions, [SIMD3<Float>(1, 2, 3), SIMD3<Float>(-1.5, 0, 9.25)])
        XCTAssertEqual(c.colors, [SIMD4<UInt8>(10, 20, 30, 255), SIMD4<UInt8>(255, 0, 1, 255)])
    }

    func testReadsAFileAndItsVertexCount() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-\(UUID().uuidString).ply")
        try binary(header, two).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(PlyCloud.vertexCount(url), 2)
        XCTAssertEqual(try PlyCloud.read(url, maxPoints: 100).count, 2)
    }

    func testThinsByAStride() throws {
        let c = try PlyCloud.parse(binary(header, two), maxPoints: 1)
        XCTAssertEqual(c.total, 2)
        XCTAssertEqual(c.positions, [SIMD3<Float>(1, 2, 3)])
    }

    func testRefusesATruncatedBody() {
        let d = binary(header, two)
        XCTAssertThrowsError(try PlyCloud.parse(d.prefix(d.count - 1), maxPoints: 100))
    }

    func testRefusesATruncatedHeader() {
        XCTAssertThrowsError(try PlyCloud.parse(Data(header.utf8).prefix(40), maxPoints: 100))
        XCTAssertThrowsError(try PlyCloud.parse(Data(), maxPoints: 100))
    }

    func testRefusesWrongHeaders() {
        let bad = [
            header.replacingOccurrences(of: "ply\n", with: "obj\n"),
            header.replacingOccurrences(of: "binary_little_endian", with: "binary_big_endian"),
            header.replacingOccurrences(of: "element vertex 2", with: "element face 2"),
            header.replacingOccurrences(of: "element vertex 2", with: "element vertex -1"),
            header.replacingOccurrences(of: "element vertex 2", with: "element vertex 9223372036854775807"),
            header.replacingOccurrences(of: "property float z\n", with: ""),
            header.replacingOccurrences(of: "property float z", with: "property list uchar int z"),
        ]
        for h in bad {
            XCTAssertThrowsError(try PlyCloud.parse(binary(h, two), maxPoints: 100), h)
        }
    }

    func testReadsAscii() throws {
        let text = "ply\nformat ascii 1.0\nelement vertex 2\nproperty float x\nproperty float y\nproperty float z\nend_header\n1 2 3\n4 5 6\n"
        let c = try PlyCloud.parse(Data(text.utf8), maxPoints: 100)
        XCTAssertEqual(c.positions, [SIMD3<Float>(1, 2, 3), SIMD3<Float>(4, 5, 6)])
        XCTAssertNil(c.colors)
        let short = text.replacingOccurrences(of: "4 5 6\n", with: "")
        XCTAssertThrowsError(try PlyCloud.parse(Data(short.utf8), maxPoints: 100))
    }

    func testLiveCloudTakesLevelColours() {
        let c = PlyCloud(xyz: [0, 0, 0, 1, 1, 1], levels: [0, 9])
        XCTAssertEqual(c.count, 2)
        XCTAssertEqual(c.levels, [0, 3])
        XCTAssertEqual(c.colors?.last, SIMD4<UInt8>(0x31, 0xAA, 0x40, 255))
    }

    func testBoundsIgnoreAStray() {
        var p = (0..<100).map { SIMD3<Float>(Float($0 % 10), 0, 0) }
        p.append(SIMD3<Float>(10_000, 0, 0))
        let c = PlyCloud(positions: p, colors: nil)
        XCTAssertLessThan(c.radius, 20)
    }

    func testHeightRamp() {
        XCTAssertEqual(HeightRamp.rgb(1), SIMD4<UInt8>(0xFD, 0xE7, 0x25, 255))
        XCTAssertEqual(HeightRamp.rgb(0, onLight: true), SIMD4<UInt8>(0x44, 0x01, 0x54, 255))
        XCTAssertEqual(HeightRamp.rgb(-3), HeightRamp.rgb(0))
        let flat = HeightRamp.range([SIMD3<Float>(0, 0, 10), SIMD3<Float>(1, 1, 10)])
        XCTAssertEqual(flat, HeightRamp.ZRange(lo: 7.5, hi: 12.5))
        let p = (0...100).map { SIMD3<Float>(0, 0, Float($0)) }
        let r = HeightRamp.range(p)
        XCTAssertEqual(r, HeightRamp.ZRange(lo: 1, hi: 99))
        let colours = HeightRamp.colours(p, r)
        XCTAssertEqual(colours.first, HeightRamp.rgb(0))
        XCTAssertEqual(colours.last, HeightRamp.rgb(1))
    }

    func testOverlayGeometryForAllRotations() {
        let frame = CGSize(width: 640, height: 480)
        // where the frame's top left corner lands, in a view of the turned frame's own size
        let cases: [(Int, CGSize, CGPoint)] = [
            (0, CGSize(width: 640, height: 480), CGPoint(x: 0, y: 0)),
            (90, CGSize(width: 480, height: 640), CGPoint(x: 480, y: 0)),
            (180, CGSize(width: 640, height: 480), CGPoint(x: 640, y: 480)),
            (270, CGSize(width: 480, height: 640), CGPoint(x: 0, y: 640)),
        ]
        for (rotation, view, corner) in cases {
            let m = PreviewGeometry.transform(frame: frame, rotation: rotation, view: view)
            let p = CGPoint.zero.applying(m)
            XCTAssertEqual(p.x, corner.x, accuracy: 0.001, "\(rotation)")
            XCTAssertEqual(p.y, corner.y, accuracy: 0.001, "\(rotation)")
            let opposite = CGPoint(x: 640, y: 480).applying(m)
            XCTAssertEqual(opposite.x, view.width - corner.x, accuracy: 0.001, "\(rotation)")
            XCTAssertEqual(opposite.y, view.height - corner.y, accuracy: 0.001, "\(rotation)")
        }
    }

    func testOverlayIsAspectFitted() {
        let r = PreviewGeometry.fit(frame: CGSize(width: 640, height: 480), rotation: 90, in: CGSize(width: 960, height: 640))
        XCTAssertEqual(r, CGRect(x: 240, y: 0, width: 480, height: 640))
    }

    func testRotationFollowsTheInterface() {
        XCTAssertEqual(PreviewGeometry.angle(for: .portrait), 90)
        XCTAssertEqual(PreviewGeometry.angle(for: .landscapeRight), 0)
        XCTAssertEqual(PreviewGeometry.angle(for: .landscapeLeft), 180)
        XCTAssertEqual(PreviewGeometry.angle(for: .portraitUpsideDown), 270)
        XCTAssertEqual(PreviewGeometry.normalized(-90), 270)
    }
}
