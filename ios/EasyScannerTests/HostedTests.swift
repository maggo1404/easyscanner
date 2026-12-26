import XCTest
@testable import EasyScanner

// The hosted mode over real local sockets against a camera made up here: the
// routes, a recording and a live stream with a host of the test's own. The
// cases are those of the Android app's HostedApiTest and HostedStreamTest.

private let hostedJpeg = Data([0xFF, 0xD8] + Array(repeating: 7, count: 2000) + [0xFF, 0xD9])

private final class HostedFakeVideo: HostedVideo {
    private var dir: URL?
    var failure: String?
    var frames = 0
    var chunks = 0

    func open(_ film: HostedFilm, dir: URL) throws -> FilmSpec {
        self.dir = dir
        return FilmSpec(cameraId: "back", activeArray: (4032, 3024), size: (640, 480), fps: film.fps, codec: "video/avc",
                        encoder: "fake", bitrate: film.bitrate, bitrateMode: film.bitrateMode, quality: nil, keyFrameIntervalS: 1)
    }

    func start() throws { frames += 30 }

    func stop() throws {
        guard let dir else { return }
        chunks += 1
        try Data(repeating: 5, count: 4096).write(to: dir.appending(path: FilmFiles.name("video", chunks, "mp4")))
    }

    func close() throws {}
}

/// Sends a frame and its record every 30 ms while fed.
private final class HostedFakeStreamVideo: HostedStreamVideo, @unchecked Sendable {
    private let sink = Locked<(any StreamVideoSink)?>(nil)
    private var ticker: Ticker?
    var failure: String? { nil }

    func open(_ film: StreamFilm, sink: any StreamVideoSink) throws -> StreamVideoSpec {
        self.sink.value = sink
        let spec = FilmSpec(cameraId: "back", activeArray: (4032, 3024), size: (640, 480), fps: film.fps, codec: "video/avc",
                            encoder: "fake", bitrate: film.bitrate, bitrateMode: film.bitrateMode, quality: nil, keyFrameIntervalS: film.keyFrameS)
        return StreamVideoSpec(film: spec, lowLatency: film.lowLatency, engineCamera: JSON.obj(["id": "back"]))
    }

    func feed(_ on: Bool) throws {
        ticker?.stop()
        ticker = nil
        if !on { return }
        ticker = Ticker(ms: 30, name: "fake-film") { [sink] in
            guard let out = sink.value else { return }
            let ts = HostClock.ns() / 1000 * 1000
            out.codecConfig(Data([0, 0, 0, 1, 0x67]))
            out.result(FilmFrame(tsNs: ts))
            out.output(ptsUs: ts / 1000, key: true, accessUnit: Data([0, 0, 0, 1, 0x65, 1, 2, 3]))
        }
    }

    func keyFrame() {}

    func still(_ done: @escaping (Result<StillPhoto, HostedCameraError>) -> Void) {
        done(.success(StillPhoto(jpeg: hostedJpeg, timestampNs: HostClock.ns(), width: 4032, height: 3024)))
    }

    func close() {
        try? feed(false)
        sink.value = nil
    }

    func color() -> JSON? { nil }
}

private final class HostedFakeCamera: HostedCamera, @unchecked Sendable {
    private let locked = Locked<HostedProfile?>(nil)
    private let fakeVideo = HostedFakeVideo()
    private let fakeStream = HostedFakeStreamVideo()

    var video: any HostedVideo { fakeVideo }
    var stream: any HostedStreamVideo { fakeStream }

    func state() -> HostedCameraState {
        let p = locked.value
        return HostedCameraState(state: "ready", mode: p == nil ? "auto" : "locked", settled: true, cameraId: "back",
                                 stillSize: FrameSize(width: 4032, height: 3024), profile: p)
    }

    func capabilities() -> JSON { JSON.obj(["cameras": [String]()]) }

    func lock(_ hint: JSON) throws -> HostedProfile {
        let p = HostedProfile(exposureNs: 8_000_000, iso: 100, focusDiopters: 2, wbMode: "manual", torch: false)
        locked.value = p
        return p
    }

    func profile(_ patch: JSON) throws -> HostedProfile { try lock(patch) }
    func unlock() throws { locked.value = nil }

    func shoot(onExposed: @escaping (HostedFrame) -> Void, onPhoto: @escaping (Result<StillPhoto, HostedCameraError>) -> Void) {
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) {
            let ts = HostClock.ns()
            onExposed(HostedFrame(sensorTimestampNs: ts, exposureNs: 8_000_000, iso: 100, focusDiopters: 2))
            onPhoto(.success(StillPhoto(jpeg: hostedJpeg, timestampNs: ts, width: 4032, height: 3024)))
        }
    }

    func preview() -> (Int64, Data)? { (1, hostedJpeg) }
    func tilt() -> JSON { JSON.obj(["available": false]) }
    func calibration() -> JSON? { nil }
    func device() -> JSON { JSON.obj(["storage_free_bytes": 1_000_000_000, "battery_pct": 50]) }
    func imu() -> MotionCursor? { nil }
}

private struct HostedAnswer {
    var status: Int
    var headers: [String: String]
    var body: Data

    var json: JSON { (try? JSON.parse(body)) ?? .null }
}

/// One kept-alive connection to the server under test.
private final class HostedTestClient {
    private let socket: TCPSocket
    private let reader: TCPSocket.Reader

    init(port: Int) throws {
        socket = try TCPSocket.connect(ip: "127.0.0.1", port: port, timeoutMs: 2000)
        socket.setReadTimeout(ms: 5000)
        reader = TCPSocket.Reader(socket)
    }

    deinit { socket.close() }

    func send(_ method: String, _ path: String, _ body: String = "") throws -> HostedAnswer {
        try raw("\(method) \(path) HTTP/1.1\r\nHost: phone\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)", head: method == "HEAD")
    }

    func raw(_ request: String, head: Bool = false) throws -> HostedAnswer {
        try socket.write(Data(request.utf8))
        return try answer(head: head)
    }

    func answer(head: Bool = false) throws -> HostedAnswer {
        var bytes: [UInt8] = []
        while bytes.suffix(4) != [13, 10, 13, 10] {
            bytes.append(try XCTUnwrap(try reader.byte(), "the connection closed inside the head"))
        }
        let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")
        let status = try XCTUnwrap(Int(lines[0].components(separatedBy: " ")[1]))
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = head ? 0 : Int(headers["content-length"] ?? "") ?? 0
        return HostedAnswer(status: status, headers: headers, body: try reader.upTo(length))
    }
}

private final class HostedRig {
    let root: URL
    let camera = HostedFakeCamera()
    let screen = StreamScreen()
    let api: HostedAPI
    let server: HostedHTTPServer

    init() throws {
        root = URL.temporaryDirectory.appending(path: "hosted-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let api = HostedAPI(camera: camera, store: root.appending(path: "shots", directoryHint: .isDirectory), appVersion: "test",
                            recordings: root.appending(path: "recordings", directoryHint: .isDirectory), streamPort: 0,
                            calibrationDir: root, screen: screen)
        self.api = api
        server = try HostedHTTPServer(port: 0) { api.handle($0) }
    }

    func client() throws -> HostedTestClient { try HostedTestClient(port: server.port) }

    func close() {
        server.close()
        api.close()
        try? FileManager.default.removeItem(at: root)
    }
}

final class HostedRouteTests: XCTestCase {
    private var rig: HostedRig!

    override func setUpWithError() throws { rig = try HostedRig() }
    override func tearDown() { rig.close() }

    func testStatusLockAndShot() throws {
        let c = try rig.client()
        let status = try c.send("GET", "/status")
        XCTAssertEqual(status.status, 200)
        XCTAssertEqual(status.json.string("app"), "easyscanner")
        XCTAssertEqual(status.json.string("protocol"), "easyscanner.hosted")
        XCTAssertEqual(status.json["device"]?.string("manufacturer"), "Apple")
        XCTAssertEqual(status.json.int("storage_free_bytes"), 1_000_000_000)
        XCTAssertNil(status.json["device"]?["storage_free_bytes"])

        XCTAssertEqual(try c.send("POST", "/shots", #"{"id":"a1"}"#).status, 409)
        XCTAssertEqual(try c.send("POST", "/lock", "{}").status, 200)

        let shot = try c.send("POST", "/shots", #"{"id":"a1","wait":"stored"}"#)
        XCTAssertEqual(shot.status, 201)
        XCTAssertEqual(shot.json.string("state"), "stored")
        XCTAssertEqual(shot.json.string("sha256"), sha256Hex(hostedJpeg))
        XCTAssertEqual(shot.json.string("paired"), "timestamp")

        let jpeg = try c.send("GET", "/shots/a1.jpg?wait_ms=1000")
        XCTAssertEqual(jpeg.status, 200)
        XCTAssertEqual(jpeg.headers["x-sha256"], sha256Hex(hostedJpeg))
        XCTAssertEqual(jpeg.body, hostedJpeg)

        // a known id is never shot twice
        XCTAssertEqual(try c.send("POST", "/shots", #"{"id":"a1","wait":"stored"}"#).status, 200)
        XCTAssertEqual(try c.send("GET", "/shots").json.arrayValue?.count, 1)
        XCTAssertEqual(try c.send("DELETE", "/shots/a1").status, 200)
        XCTAssertEqual(try c.send("GET", "/shots/a1").status, 404)
    }

    func testRefusalsAndHeadOnOneConnection() throws {
        let c = try rig.client()
        XCTAssertEqual(try c.send("GET", "/nothing").status, 404)
        XCTAssertEqual(try c.send("DELETE", "/status").status, 405)
        XCTAssertEqual(try c.send("POST", "/record/close", "{}").status, 409)
        XCTAssertEqual(try c.send("POST", "/shots", #"{"id":"../x"}"#).status, 400)
        XCTAssertEqual(try c.send("POST", "/lock", "[1]").status, 400)
        let head = try c.send("HEAD", "/healthz")
        XCTAssertEqual(head.status, 200)
        XCTAssertEqual(head.headers["content-length"], "2")
        let ok = try c.send("GET", "/healthz")
        XCTAssertEqual(String(decoding: ok.body, as: UTF8.self), "ok")
        XCTAssertEqual(ok.headers["connection"], "keep-alive")
    }

    func testMalformedRequestAndTooManyConnections() throws {
        XCTAssertEqual(try rig.client().raw("nonsense\r\n\r\n").status, 400)

        let server = try HostedHTTPServer(port: 0, maxConnections: 1) { _ in HostedResponse.error(404, "none") }
        defer { server.close() }
        let first = try HostedTestClient(port: server.port)
        XCTAssertEqual(try first.send("GET", "/a").status, 404)
        let second = try HostedTestClient(port: server.port)
        XCTAssertEqual(try second.answer().status, 503)
    }

    func testRecording() throws {
        let c = try rig.client()
        let open = #"{"rec_id":"r1","fps":30,"bitrate":8000000,"chunk_s":5}"#
        XCTAssertEqual(try c.send("POST", "/record/open", open).status, 409)
        XCTAssertEqual(try c.send("POST", "/lock", "{}").status, 200)
        let opened = try c.send("POST", "/record/open", open)
        XCTAssertEqual(opened.status, 200)
        XCTAssertEqual(opened.json.string("state"), "open")
        XCTAssertEqual(try c.send("POST", "/record/start", "{}").json.string("state"), "filming")
        XCTAssertEqual(try c.send("POST", "/shots", #"{"id":"a2"}"#).status, 409)
        XCTAssertEqual(try c.send("POST", "/record/stop", "{}").json.string("state"), "open")
        let closed = try c.send("POST", "/record/close", "{}")
        XCTAssertEqual(closed.json.string("state"), "closed")
        XCTAssertEqual(closed.json.string("outcome"), "done")
        let names = closed.json["files"]?.arrayValue?.map { $0.string("name") } ?? []
        XCTAssertEqual(Set(names), ["video_0001.mp4", "run.json"])

        let file = try c.send("GET", "/record/r1/files/video_0001.mp4")
        XCTAssertEqual(file.status, 200)
        XCTAssertEqual(file.headers["x-sha256"], sha256Hex(file.body))
        XCTAssertEqual(file.body.count, 4096)
        XCTAssertEqual(try c.send("DELETE", "/record/r1/files/video_0001.mp4").status, 200)
        XCTAssertEqual(try c.send("GET", "/record/r1/files/video_0001.mp4").status, 404)
    }

    func testStream() throws {
        let c = try rig.client()
        XCTAssertEqual(try c.send("POST", "/stream/open", "{}").status, 409)
        XCTAssertEqual(try c.send("POST", "/lock", "{}").status, 200)
        let open = try c.send("POST", "/stream/open", #"{"imu_hz":0}"#)
        XCTAssertEqual(open.status, 200)
        XCTAssertEqual(open.json.string("state"), "listening")
        let streamId = open.json.string("stream_id")
        let port = Int(try XCTUnwrap(open.json.int("port")))
        XCTAssertEqual(try c.send("POST", "/unlock", "{}").status, 409)

        let socket = try TCPSocket.connect(ip: "127.0.0.1", port: port, timeoutMs: 2000)
        defer { socket.close() }
        socket.setReadTimeout(ms: 5000)
        let input = TCPSocket.Reader(socket)
        let reader = StreamReader(from: .phone) { try input.upTo($0) }
        let hello = JSON.obj(["schema": StreamProtocol.schema, "role": "host", "stream_id": streamId, "accepts": Array(1...11)])
        try socket.write(try XCTUnwrap(StreamProtocol.json(StreamProtocol.hostHello, hello.text)))

        var sawHello = false
        var frames = 0
        var read = 0
        while frames < 3, read < 200 {
            let m = try XCTUnwrap(try reader.next())
            read += 1
            switch m {
            case .json(StreamProtocol.hello, let text):
                XCTAssertEqual(try JSON.parse(text)["clocks"]?.string("video_timebase"), "sensor")
                XCTAssertEqual(try JSON.parse(text)["device"]?.string("platform"), "ios")
                sawHello = true
            case .clockPing(let seq, let t1):
                let pong = StreamMessage.clockPong(seq: seq, t1Ns: t1, t2Us: 1, t3Us: 2, boot: 1)
                try socket.write(try XCTUnwrap(StreamProtocol.encode(pong)))
            case .frame:
                frames += 1
            default:
                break
            }
        }
        XCTAssertTrue(sawHello)
        XCTAssertEqual(frames, 3)

        var floats = [Float](repeating: 0, count: H.count)
        floats[H.frameW] = 640
        floats[H.frameH] = 480
        let result = StreamMessage.result(tsNs: HostClock.ns(), headerLen: H.count, floats: floats)
        try socket.write(try XCTUnwrap(StreamProtocol.encode(result)))
        try socket.write(try XCTUnwrap(StreamProtocol.json(StreamProtocol.hostEnd, #"{"reason":"done"}"#)))
        socket.finishWriting()

        let until = Date(timeIntervalSinceNow: 5)
        while try c.send("GET", "/status").json["stream"] != nil, Date() < until { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertNil(try c.send("GET", "/status").json["stream"])
        XCTAssertEqual(rig.screen.now.resultCount, 1)

        let closed = try c.send("POST", "/stream/close", "{}")
        XCTAssertEqual(closed.status, 200)
        XCTAssertEqual(closed.json.string("state"), "closed")
        XCTAssertEqual(closed.json.string("stream_id"), streamId)
    }
}

final class HostedCaptureFilesTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL.temporaryDirectory.appending(path: "capture-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    func testEngineFramesCountCompleteLines() throws {
        let log = root.appending(path: "engine.jsonl")
        try Data("{\"k\":\"frame\"}\n{\"k\":\"imu\"}\n{\"k\":\"frame\"}\n{\"k\":\"frame\"".utf8).write(to: log)
        XCTAssertEqual(CaptureFiles.engineFrames(log), 2)
        XCTAssertNil(CaptureFiles.engineFrames(root.appending(path: "none")))
    }

    func testCalibrationSnapshotAndChanges() throws {
        let files = root.appending(path: "files", directoryHint: .isDirectory)
        let capture = root.appending(path: "capture", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        try Data("1".utf8).write(to: files.appending(path: "laser_plane.json"))
        XCTAssertEqual(try CaptureFiles.snapshot(files: files, capture: capture), ["laser_plane.json"])
        XCTAssertEqual(try CaptureFiles.changedAtClose(files: files, capture: capture), [])
        try Data("2".utf8).write(to: files.appending(path: "laser_plane.json"))
        XCTAssertEqual(try CaptureFiles.changedAtClose(files: files, capture: capture), ["laser_plane.json"])
    }

    func testFolderIsNeverReused() throws {
        let first = CaptureFiles.folder(root, "20260101T000000Z")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
        XCTAssertEqual(CaptureFiles.folder(root, "20260101T000000Z").lastPathComponent, "20260101T000000Z-2")
    }
}
