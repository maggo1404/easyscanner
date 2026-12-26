import XCTest
@testable import EasyScanner

// The phone's side of the live stream and of the files around it, held to the
// same golden messages and the same cases as the Android app's JVM tests
// (StreamProtocolTest, StreamFixturesTest, StreamQueueTest, StreamPairingTest,
// ImuFilesTest, ClockClientTest, FilmVideoTest).

private let streamId = "5f1c2a9e0b7d"
private let t0: Int64 = 218_388_412_345_678

/// The golden messages in the Android app's test resources. The simulator
/// reads the host's disk, so the path comes from this file's own.
private let fixtures = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("android/app/src/test/resources/stream", isDirectory: true)

private func fixture(_ name: String) throws -> Data {
    try Data(contentsOf: fixtures.appendingPathComponent(name))
}

private func reader(_ data: Data, _ from: StreamSide) -> StreamReader {
    var at = 0
    return StreamReader(from: from) { n in
        let take = min(n, data.count - at)
        let start = data.startIndex + at
        at += take
        return Data(data[start..<start + take])
    }
}

/// The side that sends a file's first message, by its type.
private func sender(_ d: Data) -> StreamSide {
    d.count > 4 && d[d.startIndex + 4] >= 64 ? .host : .phone
}

private func payload(_ message: Data) -> Data { Data(message.dropFirst(StreamProtocol.headBytes)) }

private func decoded(_ message: Data) throws -> StreamMessage {
    let type = Int(message[message.startIndex + 4])
    return try XCTUnwrap(try StreamProtocol.decode(type, payload(message)))
}

private func le(_ fill: (inout ByteWriter) -> Void) -> Data {
    var w = ByteWriter()
    fill(&w)
    return w.data
}

private func object(_ text: String) throws -> JSON { try JSON.parse(text) }

// MARK: - Golden files

final class StreamFixtureTests: XCTestCase {
    private let valid: [(String, Int)] = [
        ("01_hello.bin", 1), ("02_frame.bin", 2), ("03_codec_config.bin", 3), ("04_imu.bin", 4), ("05_clock_ping.bin", 5),
        ("06_clock_done.bin", 6), ("07_status.bin", 7), ("08_still.bin", 8), ("09_config.bin", 9), ("10_command.bin", 10),
        ("11_end.bin", 11), ("64_hello.bin", 64), ("65_clock_pong.bin", 65), ("66_key_frame.bin", 66), ("67_result.bin", 67),
        ("68_cloud.bin", 68), ("69_still_request.bin", 69), ("70_command_answer.bin", 70), ("71_messages.bin", 71),
        ("72_calibration.bin", 72), ("73_host_status.bin", 73), ("74_end.bin", 74),
    ]
    private let sequences = ["seq_skip_unknown.bin", "seq_grown_clock_pong.bin"]
    private let bad = [
        "bad_length_zero.bin", "bad_length_over.bin", "bad_still_over.bin", "bad_imu_partial.bin", "bad_clock_ping_short.bin",
        "bad_clock_done_short.bin", "bad_clock_pong_short.bin", "bad_frame_short.bin", "bad_frame_record_overrun.bin",
        "bad_frame_no_ts.bin", "bad_json_array.bin", "bad_json_bom.bin", "bad_json_utf8.bin", "bad_json_broken.bin",
        "bad_still_short.bin", "bad_still_json_overrun.bin", "bad_result_short.bin", "bad_result_header.bin",
        "bad_result_ragged.bin", "bad_cloud_count.bin", "bad_cloud_short.bin", "bad_truncated.bin",
    ]

    /// The one message of a file, checked to be written back byte for byte.
    private func golden(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws -> StreamMessage {
        let data = try fixture(name)
        let r = reader(data, sender(data))
        let m = try XCTUnwrap(try r.next(), "\(name): empty", file: file, line: line)
        XCTAssertNil(try r.next(), "\(name): one message", file: file, line: line)
        XCTAssertEqual(StreamProtocol.encode(m), data, "\(name): written again byte for byte", file: file, line: line)
        return m
    }

    private func json(_ name: String) throws -> (String, JSON) {
        guard case .json(_, let text) = try golden(name) else { throw StreamError.broken("\(name): not a JSON message") }
        return (text, try object(text))
    }

    func testEveryFileIsKnown() throws {
        let onDisk = try FileManager.default.contentsOfDirectory(atPath: fixtures.path).filter { $0.hasSuffix(".bin") }
        XCTAssertEqual(Set(onDisk), Set(valid.map { $0.0 } + sequences + bad))
    }

    func testEveryTypeHasAGoldenMessageThatGoesBackByteForByte() throws {
        for (name, type) in valid {
            XCTAssertEqual(try golden(name).type, type, name)
        }
    }

    func testThePhonesMessagesHoldTheContractsValues() throws {
        let (hello, helloBody) = try json("01_hello.bin")
        let h = try StreamProtocol.checkHello(hello, from: .phone, streamId: streamId)
        XCTAssertEqual(h.accepts, Set(64...74))
        XCTAssertEqual(helloBody["app_version"]?.stringValue, "0.7.0")

        guard case .frame(let pts, let flags, let record, let au) = try golden("02_frame.bin") else { return XCTFail("02: no frame") }
        XCTAssertEqual(pts, 218_388_412_345)
        XCTAssertEqual(flags & StreamProtocol.flagKey, 1)
        XCTAssertEqual(record, "{\"ts_ns\":218388412345678,\"frame_number\":4411,\"exposure_ns\":4000000,\"iso\":200}")
        XCTAssertEqual(au, Data([0, 0, 0, 1, 0x26, 0x01, 0xAF, 0x09, 0x40, 0x8A]))

        guard case .codecConfig(let config) = try golden("03_codec_config.bin") else { return XCTFail("03: no codec config") }
        XCTAssertEqual(config.count, 24)
        XCTAssertEqual(Data(config.prefix(6)), Data([0, 0, 0, 1, 0x40, 0x01]))

        guard case .imu(let tNs, let kind, let xyz) = try golden("04_imu.bin") else { return XCTFail("04: no IMU") }
        XCTAssertEqual(tNs, [1_000_000_000, 1_002_500_000])
        XCTAssertEqual(kind, [1, 2])
        XCTAssertEqual(xyz, [0.5, -0.25, 1.0, 0.0, 9.75, -0.125])

        guard case .clockPing(let seq, let t1) = try golden("05_clock_ping.bin") else { return XCTFail("05: no ping") }
        XCTAssertEqual(seq, 7)
        XCTAssertEqual(t1, 218_388_400_000_000)
        guard case .clockDone(let s2, let a, let b, let c, let d, let boot) = try golden("06_clock_done.bin") else { return XCTFail("06: no done") }
        XCTAssertEqual(s2, 7)
        XCTAssertEqual([a, b, c, d], [218_388_400_000_000, 123_456_789_012, 123_456_789_410, 218_388_408_120_000])
        XCTAssertEqual(boot, 3_735_928_559)

        let status = try json("07_status.bin").1
        XCTAssertEqual(status["frames_sent"]?.intValue, 298)
        XCTAssertEqual(status["queue_ms"]?.doubleValue, 33.5)
        XCTAssertNil(status["result_latency_ms"])

        guard case .still(let meta, let jpeg) = try golden("08_still.bin") else { return XCTFail("08: no still") }
        let m = try object(meta)
        XCTAssertEqual(m["id"]?.stringValue, "p0007")
        XCTAssertEqual(m["ts_ns"]?.intValue, t0)
        XCTAssertNil(m["error"])
        XCTAssertEqual(jpeg, Data([0xFF, 0xD8, 0xFF, 0xD9]))

        XCTAssertEqual(try json("09_config.bin").0, "{\"camera\":{\"id\":\"0\"}}")
        let command = try json("10_command.bin").1
        XCTAssertEqual(command["seq"]?.intValue, 12)
        XCTAssertEqual(command["code"]?.intValue, 8)
        XCTAssertNil(command["arg"])
        XCTAssertEqual(try json("11_end.bin").1["reason"]?.stringValue, "user")
    }

    func testTheHostsMessagesHoldTheContractsValues() throws {
        let (hello, body) = try json("64_hello.bin")
        let h = try StreamProtocol.checkHello(hello, from: .host, streamId: streamId)
        XCTAssertEqual(h.accepts, Set(1...11))
        XCTAssertEqual(body["clock"]?["boot"]?.intValue, 3_735_928_559)
        XCTAssertEqual(body["engine"]?["frame_out_header"]?.intValue, 78)

        guard case .clockPong(let seq, let a, let b, let c, let boot) = try golden("65_clock_pong.bin") else { return XCTFail("65: no pong") }
        XCTAssertEqual(seq, 7)
        XCTAssertEqual([a, b, c], [218_388_400_000_000, 123_456_789_012, 123_456_789_410])
        XCTAssertEqual(boot, 3_735_928_559)
        guard case .keyFrame = try golden("66_key_frame.bin") else { return XCTFail("66: no key frame") }

        guard case .result(let ts, let header, let floats) = try golden("67_result.bin") else { return XCTFail("67: no result") }
        XCTAssertEqual(ts, t0)
        XCTAssertEqual(header, 3)
        XCTAssertEqual(floats.map(\.bitPattern), [Float(640).bitPattern, Float(480).bitPattern, 0x7FC0_0000, Float(1).bitPattern, Float(2.5).bitPattern])

        guard case .cloud(let cts, let xyz, let levels) = try golden("68_cloud.bin") else { return XCTFail("68: no cloud") }
        XCTAssertEqual(cts, t0)
        XCTAssertEqual(xyz, [1, -2, 300.5, 0, 0, -0.125])
        XCTAssertEqual(levels, [1, 3])

        let request = try json("69_still_request.bin").1
        XCTAssertTrue(StreamProtocol.validId(request.string("id")))
        XCTAssertEqual(request["meta"]?["pose"]?.intValue, 3)
        XCTAssertEqual(try json("70_command_answer.bin").1["answer"]?.stringValue, "scanning")
        XCTAssertEqual(try json("71_messages.bin").1["imu"]?.stringValue, "±2 µs")
        let calibration = try json("72_calibration.bin").1
        XCTAssertTrue(CaptureFiles.calibrationFiles.contains(calibration.string("name")))
        XCTAssertNil(calibration["content"])
        XCTAssertEqual(try json("73_host_status.bin").1["writing"]?.boolValue, true)
        XCTAssertEqual(try json("74_end.bin").1["reason"]?.stringValue, "done")
    }

    func testUnknownTypesAreSkippedAndGrownClockMessagesRead() throws {
        let r = reader(try fixture("seq_skip_unknown.bin"), .phone)
        guard case .json(let type, let text)? = try r.next() else { return XCTFail("no END") }
        XCTAssertEqual(type, StreamProtocol.end)
        XCTAssertEqual(try object(text)["reason"]?.stringValue, "")
        XCTAssertNil(try r.next())
        XCTAssertEqual(r.skipped, 3)

        let grown = try fixture("seq_grown_clock_pong.bin")
        let pong = try XCTUnwrap(try reader(grown, .host).next())
        // written as this version writes it: the fields it knows
        let plain = try fixture("65_clock_pong.bin")
        XCTAssertEqual(StreamProtocol.encode(pong), plain)
        XCTAssertEqual(grown.count, plain.count + 4)
    }

    func testEveryRefusalIsRefused() throws {
        for name in bad {
            let data = try fixture(name)
            do {
                _ = try reader(data, sender(data)).next()
                XCTFail("\(name): taken")
            } catch let e as StreamError {
                XCTAssertEqual(e.kind == .ended, name == "bad_truncated.bin", "\(name): \(e)")
            }
        }
        // the limits are read before the payload: these files are the head alone
        XCTAssertEqual(try fixture("bad_length_over.bin").count, 5)
    }
}

// MARK: - Protocol

final class StreamProtocolTests: XCTestCase {
    /// Written, read back, written again: the same bytes.
    @discardableResult
    private func roundTrip(_ m: StreamMessage) throws -> StreamMessage {
        let bytes = try XCTUnwrap(StreamProtocol.encode(m))
        XCTAssertEqual(Int(ByteReader(bytes).peekU32()), bytes.count - 4)
        XCTAssertEqual(Int(bytes[bytes.startIndex + 4]), m.type)
        let back = try decoded(bytes)
        XCTAssertEqual(StreamProtocol.encode(back), bytes)
        return back
    }

    private func refused(_ type: Int, _ data: Data, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try StreamProtocol.decode(type, data), "type \(type), \(data.count) bytes", file: file, line: line)
    }

    func testEveryMessageGoesOutAndComesBack() throws {
        for type in [1, 7, 9, 10, 11, 64, 69, 70, 71, 72, 73, 74] {
            guard case .json(_, let text) = try roundTrip(.json(type: type, text: "{\"k\":\"µ\",\"n\":1}")) else { return XCTFail("\(type)") }
            XCTAssertEqual(try object(text)["k"]?.stringValue, "µ")
        }
        try roundTrip(.frame(ptsUs: t0 / 1000, flags: 1, record: "{\"ts_ns\":\(t0),\"frame_number\":1}", accessUnit: Data([0, 0, 0, 1, 0x26])))
        try roundTrip(.codecConfig(Data([0, 0, 0, 1, 0x40])))
        try roundTrip(.codecConfig(Data()))
        try roundTrip(.imu(tNs: [-2, Int64.max], kind: [4, -1], xyz: [0.5, -0.25, .nan, 1, 2, 3]))
        try roundTrip(.clockPing(seq: .max, t1Ns: t0))
        try roundTrip(.clockDone(seq: 3, t1Ns: 1, t2Us: 2, t3Us: 3, t4Ns: 4, boot: 0xDEAD_BEEF))
        try roundTrip(.still(json: "{\"id\":\"p1\",\"error\":null}", jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9])))
        try roundTrip(.still(json: "{\"id\":\"p1\",\"error\":\"busy\"}", jpeg: Data()))
        try roundTrip(.clockPong(seq: 1, t1Ns: -1, t2Us: 5, t3Us: 6, boot: .max))
        try roundTrip(.keyFrame)
        try roundTrip(.result(tsNs: t0, headerLen: 2, floats: [1, .nan, -0.0]))
        try roundTrip(.result(tsNs: t0, headerLen: 0, floats: []))
        try roundTrip(.cloud(tsNs: t0, xyz: [1, 2, 3], levels: [3]))
        try roundTrip(.cloud(tsNs: t0, xyz: [], levels: []))
    }

    func testTheRequiredAndKnownTypes() throws {
        XCTAssertEqual((0...255).filter { StreamProtocol.isRequired($0) }, [1, 2, 3, 4, 5, 6, 7, 11, 64, 65, 66, 74])
        XCTAssertEqual((0...255).filter { StreamProtocol.known($0) }, Array(1...11) + Array(64...74))
        XCTAssertTrue(StreamSide.phone.sends(1) && StreamSide.phone.sends(63) && !StreamSide.phone.sends(64))
        XCTAssertTrue(StreamSide.host.sends(64) && StreamSide.host.sends(127) && !StreamSide.host.sends(128) && !StreamSide.host.sends(11))
        for type in [0, 12, 13, 63, 75, 127, 128, 255] {
            XCTAssertNil(try StreamProtocol.decode(type, Data(count: 3)))
        }
    }

    func testAPayloadShorterThanItsFieldsIsRefused() {
        for (type, n) in [(2, 16), (5, 12), (6, 40), (8, 4), (65, 32), (67, 12), (68, 12)] {
            refused(type, Data(count: n - 1))
        }
    }

    func testJsonPayloadsAreOneObjectInUtf8() throws {
        var bad = ["[]", "1", "\"x\"", "null", "", "{", "{} {}"].map { Data($0.utf8) }
        bad.append(Data([0xEF, 0xBB, 0xBF, 0x7B, 0x7D]))
        bad.append(Data([0x7B, 0x22, 0xFF, 0x22, 0x3A, 0x31, 0x7D]))
        for b in bad { refused(StreamProtocol.status, b) }
        // the text is kept as it came, spaces and key order included
        let text = "{\"b\": 1,  \"a\": 2}"
        guard case .json(_, let back)? = try StreamProtocol.decode(StreamProtocol.status, Data(text.utf8)) else { return XCTFail("no STATUS") }
        XCTAssertEqual(back, text)
    }

    func testAFrameNeedsItsRecordAndItsTime() {
        refused(StreamProtocol.frame, le {
            $0.i64(1)
            $0.u32(1)
            $0.u32(20)
            $0.bytes(Data("{\"ts_ns\":1}".utf8))
        })
        for record in ["{\"ts_ns\":1.5}", "{\"ts_ns\":\"1\"}", "{}", "[1]"] {
            let r = Data(record.utf8)
            refused(StreamProtocol.frame, le {
                $0.i64(1)
                $0.u32(0)
                $0.u32(UInt32(r.count))
                $0.bytes(r)
            })
        }
        refused(StreamProtocol.frame, le {
            $0.i64(1)
            $0.u32(0)
            $0.u32(.max)
        })
    }

    func testCountsThePayloadDoesNotHoldAreRefused() {
        func counted(_ type: Int, _ count: UInt32, _ rest: Int) {
            refused(type, le {
                $0.i64(1)
                $0.u32(count)
                $0.bytes(Data(count: rest))
            })
        }
        counted(StreamProtocol.result, 3, 8)
        counted(StreamProtocol.result, 0, 10)
        counted(StreamProtocol.result, .max, 0)
        counted(StreamProtocol.cloud, 1, 15)
        counted(StreamProtocol.cloud, 1, 32)
        counted(StreamProtocol.cloud, .max, 0)
        refused(StreamProtocol.still, le {
            $0.u32(50)
            $0.bytes(Data("{}".utf8))
        })
        refused(StreamProtocol.imu, Data(count: 25))
        refused(StreamProtocol.imu, Data(count: 23))
    }

    func testLengthsPastTheLimitsAreRefusedBeforeThePayload() {
        func head(_ length: UInt32, _ type: Int) -> Data {
            le {
                $0.u32(length)
                $0.u8(UInt8(type))
            }
        }
        func refusedOnLength(_ data: Data, _ from: StreamSide) -> Bool {
            do {
                _ = try reader(data, from).next()
                return false
            } catch let e as StreamError {
                return e.kind == .protocolBroken
            } catch {
                return false
            }
        }
        let most = UInt32(StreamProtocol.maxLength), still = UInt32(StreamProtocol.maxStillLength)
        XCTAssertTrue(refusedOnLength(Data(count: 4), .phone))
        XCTAssertTrue(refusedOnLength(head(most + 1, StreamProtocol.frame), .phone))
        XCTAssertTrue(refusedOnLength(head(most + 1, 12), .phone), "a type it skips is limited too")
        XCTAssertTrue(refusedOnLength(head(still + 1, StreamProtocol.still), .phone))
        XCTAssertTrue(refusedOnLength(head(.max, StreamProtocol.still), .phone))
        // a STILL may be longer than 16 MiB: the reader waits for its payload
        XCTAssertFalse(refusedOnLength(head(most + 1, StreamProtocol.still), .phone))
        XCTAssertFalse(refusedOnLength(head(still, StreamProtocol.still), .phone))
        // type 8 from a host is no STILL
        XCTAssertTrue(refusedOnLength(head(most + 1, StreamProtocol.still), .host))
        XCTAssertFalse(refusedOnLength(head(most, StreamProtocol.frame), .phone))
    }

    func testAMessageTooLongToReadIsNotWritten() {
        XCTAssertNil(StreamProtocol.encode(.codecConfig(Data(count: StreamProtocol.maxLength))))
        XCTAssertEqual(StreamProtocol.encode(.codecConfig(Data(count: StreamProtocol.maxLength - 1)))?.count, StreamProtocol.maxLength + 4)
    }

    func testTheEndInsideAMessageIsAnErrorAndBetweenTwoIsClean() throws {
        let end = try XCTUnwrap(StreamProtocol.json(StreamProtocol.end, "{\"reason\":\"x\"}"))
        for cut in [1, 3, 4, 5, 10] {
            XCTAssertThrowsError(try reader(Data(end.prefix(cut)), .phone).next(), "cut at \(cut)") {
                XCTAssertEqual(($0 as? StreamError)?.kind, .ended)
            }
        }
        let r = reader(end + end, .phone)
        XCTAssertEqual(try r.next()?.type, StreamProtocol.end)
        XCTAssertEqual(try r.next()?.type, StreamProtocol.end)
        XCTAssertNil(try r.next())
    }

    func testTypesTheReaderDoesNotReadAreSkippedByTheirLength() throws {
        func part(_ length: UInt32, _ type: UInt8, _ rest: [UInt8]) -> Data {
            le {
                $0.u32(length)
                $0.u8(type)
                $0.bytes(Data(rest))
            }
        }
        var data = part(4, 12, [1, 2, 3])
        data.append(part(1, 200, []))
        data.append(try XCTUnwrap(StreamProtocol.encode(.keyFrame)))
        data.append(try XCTUnwrap(StreamProtocol.encode(.result(tsNs: 1, headerLen: 0, floats: []))))
        data.append(try XCTUnwrap(StreamProtocol.json(StreamProtocol.end, "{}")))
        let phone = reader(data, .phone)
        XCTAssertEqual(try phone.next()?.type, StreamProtocol.end)
        XCTAssertEqual(phone.skipped, 4)
        let host = reader(data, .host)
        XCTAssertEqual(try host.next()?.type, StreamProtocol.keyFrame)
        XCTAssertEqual(try host.next()?.type, StreamProtocol.result)
        XCTAssertNil(try host.next())
        XCTAssertEqual(host.skipped, 3)
    }

    func testAPingIsStampedAsItGoes() throws {
        var ping = StreamProtocol.clockPing(seq: 0xFFFF_FFFE)
        StreamProtocol.stampPing(&ping, t0)
        guard case .clockPing(let seq, let t1) = try decoded(ping) else { return XCTFail("no ping") }
        XCTAssertEqual(t1, t0)
        XCTAssertEqual(seq, 0xFFFF_FFFE)
    }

    func testAFramesSentTimeIsStampedWhereItsRecordHasRoom() throws {
        let record = StreamProtocol.phoneTimes(
            "{\"ts_ns\":1,\"physical_id\":\"a:b\"}",
            resultNs: 218_000_000_100_000, encodedNs: 218_000_000_200_000, queuedNs: 218_000_000_300_000)
        var f = try XCTUnwrap(StreamProtocol.frame(ptsUs: 1, flags: 0, record: record, accessUnit: Data([9, 9])))
        func read() throws -> (String, JSON, Data) {
            guard case .frame(_, _, let r, let au) = try decoded(f) else { throw StreamError.broken("no frame") }
            return (r, try object(r), au)
        }
        XCTAssertNil(try read().1["sent_ns"])
        XCTAssertTrue(StreamProtocol.stampSent(&f, 218_000_000_400_000))
        let (stamped, o, au) = try read()
        XCTAssertEqual(stamped.utf8.count, record.utf8.count)
        XCTAssertEqual(o["sent_ns"]?.intValue, 218_000_000_400_000)
        XCTAssertEqual(o["queued_ns"]?.intValue, 218_000_000_300_000)
        XCTAssertEqual(o["physical_id"]?.stringValue, "a:b")
        XCTAssertEqual(au, Data([9, 9]))
        // a shorter time leaves blanks before it; one longer than the room, null
        XCTAssertTrue(StreamProtocol.stampSent(&f, 7))
        XCTAssertEqual(try read().1["sent_ns"]?.intValue, 7)
        XCTAssertTrue(StreamProtocol.stampSent(&f, Int64.max))
        XCTAssertNil(try read().1["sent_ns"])
        // a record without the room, and other messages, are left as they are
        var plain = try XCTUnwrap(StreamProtocol.frame(ptsUs: 1, flags: 0, record: "{\"ts_ns\":1,\"x\":5}", accessUnit: Data([9])))
        let copy = plain
        XCTAssertFalse(StreamProtocol.stampSent(&plain, 5))
        XCTAssertEqual(plain, copy)
        var ping = StreamProtocol.clockPing(seq: 1)
        XCTAssertFalse(StreamProtocol.stampSent(&ping, 5))
    }

    func testAGoodHelloIsTakenWithWhatItAccepts() throws {
        var host = JSON.obj(["schema": StreamProtocol.schema, "role": "host", "stream_id": streamId, "accepts": [1, 2, 3, 8]])
        let h = try StreamProtocol.checkHello(host.text, from: .host, streamId: streamId)
        XCTAssertEqual(h.accepts, [1, 2, 3, 8])
        XCTAssertTrue(h.mayReceive(8) && h.mayReceive(11) && !h.mayReceive(9))
        host.remove("accepts")
        let bare = try StreamProtocol.checkHello(host.text, from: .host, streamId: nil)
        XCTAssertTrue(bare.mayReceive(5) && !bare.mayReceive(8))
        let text = StreamProtocol.phoneHello(streamId: streamId, extra: JSON.obj(["note": "x"]))
        let phone = try StreamProtocol.checkHello(text, from: .phone, streamId: nil)
        XCTAssertEqual(phone.accepts, Set(64...74))
        XCTAssertEqual(phone.body["app"]?.stringValue, "easyscanner")
        XCTAssertEqual(phone.body["note"]?.stringValue, "x")
    }

    func testAWrongHelloIsRefusedAndARefusalReadAsOne() throws {
        let wrong: [(String, JSON)] = [
            ("schema", .string("easyscanner.stream.v2")), ("schema", .null), ("role", .string("phone")),
            ("stream_id", .string("aaaaaaaaaaaa")), ("stream_id", .string("5F1C2A9E0B7D")), ("stream_id", .int(5)),
            ("accepts", .array([.int(64), .int(256)])), ("accepts", .array([.int(-1)])), ("accepts", .string("64")),
            ("accepts", .array([.double(1.5)])),
        ]
        for (key, value) in wrong {
            var hello = try object(StreamProtocol.phoneHello(streamId: streamId, extra: JSON.obj([:])))
            hello.put("role", "host")
            hello.put(key, value)
            XCTAssertThrowsError(try StreamProtocol.checkHello(hello.text, from: .host, streamId: streamId), "\(key) \(value.text)") {
                XCTAssertEqual(($0 as? StreamError)?.kind, .refusal)
            }
        }
        XCTAssertThrowsError(try StreamProtocol.checkHello(StreamProtocol.refusalHello("busy"), from: .host, streamId: streamId)) {
            XCTAssertEqual(($0 as? StreamError)?.kind, .refused)
            XCTAssertEqual(($0 as? StreamError)?.description, "busy")
        }
    }

    func testIds() {
        XCTAssertTrue(StreamProtocol.validId("p0007"))
        XCTAssertTrue(StreamProtocol.validId("0"))
        XCTAssertTrue(StreamProtocol.validId("a" + String(repeating: "_", count: 79)))
        for no in ["", "_a", "a b", String(repeating: "a", count: 81), "é"] {
            XCTAssertFalse(StreamProtocol.validId(no), no)
        }
        XCTAssertTrue(StreamProtocol.validStreamId(streamId))
        for no in ["5F1C2A9E0B7D", "5f1c2a9e0b7", "5f1c2a9e0b7g"] {
            XCTAssertFalse(StreamProtocol.validStreamId(no), no)
        }
        XCTAssertTrue(StreamProtocol.validStreamId(StreamProtocol.newStreamId()))
    }
}

// MARK: - Send queue

final class StreamQueueTests: XCTestCase {
    private func frame(_ ptsUs: Int64, _ key: Bool) -> Data {
        StreamProtocol.frame(ptsUs: ptsUs, flags: key ? StreamProtocol.flagKey : 0, record: "{\"ts_ns\":\(ptsUs * 1000)}", accessUnit: Data(count: 10))!
    }

    private func status(_ n: Int) -> Data? { StreamProtocol.json(StreamProtocol.status, "{\"n\":\(n)}") }

    @discardableResult
    private func offer(_ q: StreamQueue, _ ptsUs: Int64, key: Bool) -> Bool {
        q.video(ptsUs: ptsUs, key: key, frame(ptsUs, key))
    }

    private func drain(_ q: StreamQueue) -> [StreamQueue.Item] {
        var out: [StreamQueue.Item] = []
        while let item = q.take(timeoutMs: 0) { out.append(item) }
        return out
    }

    func testAConnectionsVideoBeginsWithAKeyFrame() {
        let q = StreamQueue()
        XCTAssertFalse(offer(q, 0, key: false))
        XCTAssertTrue(q.isEmpty)
        XCTAssertEqual(q.counts.framesDropped, 1)
        XCTAssertFalse(offer(q, 33_000, key: true))
        XCTAssertFalse(offer(q, 66_000, key: false))
        XCTAssertEqual(drain(q).map(\.ptsUs), [33_000, 66_000])
        XCTAssertEqual(q.counts.framesEncoded, 3)
        q.reset()
        XCTAssertFalse(offer(q, 100_000, key: false))
        XCTAssertTrue(q.isEmpty)
    }

    func testMoreThan150msOfVideoDropsWhatCannotBeDecodedAndAsksOnce() {
        let q = StreamQueue()
        offer(q, 0, key: true)
        q.other(status(1))
        for i in 1...4 { XCTAssertFalse(offer(q, Int64(i) * 33_333, key: false)) }
        XCTAssertEqual(q.queueMs, 133.332, accuracy: 0.001)
        XCTAssertTrue(offer(q, 5 * 33_333, key: false), "the encoder is asked for a key frame")
        XCTAssertEqual(q.counts.keyFramesAsked, 1)
        XCTAssertEqual(q.counts.framesDropped, 5)
        XCTAssertFalse(offer(q, 6 * 33_333, key: false))
        XCTAssertEqual(q.counts.framesDropped, 6)
        XCTAssertFalse(offer(q, 7 * 33_333, key: true))
        let left = drain(q)
        XCTAssertEqual(left.map(\.type), [StreamProtocol.status, StreamProtocol.frame], "the status is never dropped")
        XCTAssertEqual(left.last?.ptsUs, 7 * 33_333)
        XCTAssertEqual(q.counts.framesDropped, 7)
        XCTAssertEqual(q.counts.keyFramesAsked, 1)
    }

    func testKeyFramesGoTooOldestFirst() {
        let q = StreamQueue()
        for i in 0...3 { offer(q, Int64(i) * 60_000, key: true) }
        XCTAssertEqual(drain(q).map(\.ptsUs), [60_000, 120_000, 180_000])
        XCTAssertEqual(q.counts.framesDropped, 1)
        XCTAssertEqual(q.counts.keyFramesAsked, 0)
    }

    func testAPingGoesAheadOfEverythingButThePingsBeforeIt() {
        let q = StreamQueue()
        offer(q, 0, key: true)
        q.other(status(1))
        q.ping(StreamProtocol.clockPing(seq: 1), seq: 1)
        q.ping(StreamProtocol.clockPing(seq: 2), seq: 2)
        let items = drain(q)
        XCTAssertEqual(items.map(\.ping), [true, true, false, false])
        XCTAssertEqual(items.prefix(2).map(\.pingSeq), [1, 2])
    }

    func testAConnectionThatEndsLosesWhatWasQueuedForIt() throws {
        let q = StreamQueue()
        offer(q, 0, key: true)
        offer(q, 33_000, key: false)
        q.other(status(1))
        let before = q.reset()
        XCTAssertTrue(q.isEmpty)
        XCTAssertEqual(q.counts.framesDropped, 2)
        offer(q, 66_000, key: true)
        let item = try XCTUnwrap(q.take(timeoutMs: 0))
        XCTAssertEqual(item.epoch, before)
        q.discarded(item)
        XCTAssertEqual(q.counts.framesDropped, 3)
    }

    func testTheCountersCountWhatWasWritten() {
        let q = StreamQueue()
        offer(q, 0, key: true)
        q.other(StreamProtocol.encode(.still(json: "{}", jpeg: Data(count: 5))))
        XCTAssertEqual(q.stillsWaiting, 1)
        for item in drain(q) { q.sent(item) }
        XCTAssertEqual(q.stillsWaiting, 0)
        XCTAssertEqual(q.counts.framesSent, 1)
        XCTAssertEqual(q.counts.stillsSent, 1)
        XCTAssertEqual(q.counts.bytesSent, Int64(frame(0, true).count + 5 + 4 + 2 + 5))
        XCTAssertTrue(q.lost())
        XCTAssertFalse(q.lost(), "waiting for a key frame already")
        XCTAssertEqual(q.counts.keyFramesAsked, 1)
        XCTAssertEqual(q.counts.framesDropped, 2)
        q.keyFrameAsked()
        XCTAssertEqual(q.counts.keyFramesAsked, 2)
    }

    func testASealedQueueSendsItsLastAndTakesNothingMore() {
        let q = StreamQueue()
        offer(q, 0, key: true)
        let end = StreamProtocol.json(StreamProtocol.end, "{}")
        q.seal(last: end)
        q.other(status(2))
        XCTAssertFalse(offer(q, 33_000, key: true))
        XCTAssertFalse(q.drained)
        _ = q.take(timeoutMs: 0)
        XCTAssertEqual(q.take(timeoutMs: 0)?.bytes, end)
        XCTAssertTrue(q.drained)
        XCTAssertNil(q.take(timeoutMs: 1000))
        q.close()
        XCTAssertNil(q.take(timeoutMs: 0))
    }

    func testAWaitingWriterWakesForAMessage() {
        let q = StreamQueue()
        let message = status(1)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { q.other(message) }
        let started = Date()
        XCTAssertEqual(q.take(timeoutMs: 5000)?.type, StreamProtocol.status)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }
}

// MARK: - Pairing and frame records

private func film(_ tsNs: Int64, _ number: Int64) -> FilmFrame {
    FilmFrame(tsNs: tsNs, frameNumber: number, exposureNs: 4_000_000, iso: 200, durationNs: 33_333_333, focusDiopters: 2.22)
}

final class StreamPairingTests: XCTestCase {
    private struct Sent {
        let ptsUs: Int64
        let flags: Int32
        let text: String
        let au: Data
        var record: JSON { (try? JSON.parse(text)) ?? .null }
        var number: Int64? { record["frame_number"]?.intValue }
    }

    private var sent: [Sent] = []

    private func pairing(fps: Int = 30) -> StreamPairing {
        StreamPairing(fps: fps) { [unowned self] pts, flags, record, au in
            self.sent.append(Sent(ptsUs: pts, flags: flags, text: record, au: au))
        }
    }

    /// 30 fps on the camera's clock.
    private func ts(_ i: Int) -> Int64 { 218_388_000_000_000 + Int64(i) * 33_333_333 }

    func testAResultThatCameFirstGoesWithItsOutputAtOnce() {
        let p = pairing()
        p.result(film(ts(0), 4411), nowNs: 0)
        p.output(ptsUs: ts(0) / 1000, flags: StreamProtocol.flagKey, accessUnit: Data([7]), nowNs: 0)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].ptsUs, ts(0) / 1000)
        XCTAssertEqual(sent[0].flags, StreamProtocol.flagKey)
        XCTAssertEqual(sent[0].au, Data([7]))
        XCTAssertEqual(sent[0].number, 4411)
        XCTAssertTrue(sent[0].text.hasPrefix(String(film(ts(0), 4411).json.text.dropLast()) + ",\"result_ns\":"))
        XCTAssertEqual(p.lastSentNs, ts(0))
    }

    func testTheRecordSaysWhenResultAndOutputCameAndWhenItWasPaired() {
        let p = pairing()
        let t = ts(10)
        p.result(film(ts(0), 1), nowNs: t + 1_000_000)
        p.output(ptsUs: ts(0) / 1000, flags: 1, accessUnit: Data([0]), nowNs: t + 31_000_000)
        p.output(ptsUs: ts(1) / 1000, flags: 0, accessUnit: Data([1]), nowNs: t + 40_000_000)
        p.result(film(ts(1), 2), nowNs: t + 47_000_000)
        p.output(ptsUs: ts(2) / 1000, flags: 0, accessUnit: Data([2]), nowNs: t + 80_000_000)
        p.expire(nowNs: t + 181_000_000)
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(sent.map { $0.record["result_ns"]?.intValue }, [t + 1_000_000, t + 47_000_000, nil])
        XCTAssertEqual(sent.map { $0.record["encoded_ns"]?.intValue }, [t + 31_000_000, t + 40_000_000, t + 80_000_000])
        XCTAssertEqual(sent.map { $0.record["queued_ns"]?.intValue }, [t + 31_000_000, t + 47_000_000, t + 181_000_000])
        XCTAssertTrue(sent.allSatisfy { $0.record["sent_ns"] == nil })
    }

    func testTheFramesGoInTheEncodersOrderEachWithItsOwnResult() {
        let p = pairing()
        p.output(ptsUs: ts(0) / 1000, flags: 1, accessUnit: Data([0]), nowNs: 0)
        p.output(ptsUs: ts(1) / 1000, flags: 0, accessUnit: Data([1]), nowNs: 1)
        XCTAssertTrue(sent.isEmpty)
        p.result(film(ts(0), 1), nowNs: 2)
        XCTAssertEqual(sent.map(\.number), [1])
        p.result(film(ts(1), 2), nowNs: 3)
        XCTAssertEqual(sent.map(\.number), [1, 2])
        XCTAssertEqual(sent.map(\.flags), [1, 0])
    }

    func testAnOutputWithoutAResultGoesAfter100msWithItsTimeAlone() {
        let p = pairing()
        p.output(ptsUs: ts(3) / 1000, flags: 0, accessUnit: Data([3]), nowNs: 1_000_000)
        p.expire(nowNs: 100_000_000)
        XCTAssertTrue(sent.isEmpty)
        p.expire(nowNs: 101_000_000)
        XCTAssertEqual(sent.count, 1)
        let r = sent[0].record
        XCTAssertEqual(r["ts_ns"]?.intValue, ts(3) / 1000 * 1000)
        for key in ["frame_number", "exposure_ns", "iso", "duration_ns", "focus_diopters"] {
            XCTAssertNil(r[key], key)
        }
    }

    func testAnOutputWhoseResultWillNotComeGoesOnceANewerResultIsIn() {
        let p = pairing()
        p.output(ptsUs: ts(0) / 1000, flags: 1, accessUnit: Data([0]), nowNs: 0)
        p.result(film(ts(1), 2), nowNs: 1_000_000)
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(sent[0].number)
        p.output(ptsUs: ts(1) / 1000, flags: 0, accessUnit: Data([1]), nowNs: 2_000_000)
        XCTAssertEqual(sent.last?.number, 2)
    }

    func testAResultGoesWithOneOutputOnly() {
        let p = pairing()
        let t = ts(0)
        p.result(film(t, 1), nowNs: 0)
        p.output(ptsUs: t / 1000, flags: 1, accessUnit: Data([0]), nowNs: 0)
        p.output(ptsUs: (t + 2_000_000) / 1000, flags: 0, accessUnit: Data([1]), nowNs: 0)
        XCTAssertEqual(sent.count, 1)
        p.result(film(t + 2_000_000, 2), nowNs: 0)
        XCTAssertEqual(sent.map(\.number), [1, 2])
    }

    func testOutputsDoNotPileUpWhenResultsStop() {
        let p = pairing()
        for i in 0..<37 { p.output(ptsUs: ts(i) / 1000, flags: 0, accessUnit: Data([UInt8(i)]), nowNs: 0) }
        XCTAssertEqual(sent.map(\.ptsUs), (0..<5).map { ts($0) / 1000 })
    }
}

final class FrameRecordTests: XCTestCase {
    func testTheSidecarIsTheSpecifiedText() {
        let frame = FilmFrame(
            tsNs: t0, frameNumber: 4411, exposureNs: 4_000_000, iso: 200, durationNs: 33_333_333,
            focusDiopters: 2.22, focalLengthMm: 5.43, lensMoving: false, intrinsic: [3125, 3125, 2040, 1530, 0])
        let line = "{\"ts_ns\":218388412345678,\"frame_number\":4411,\"exposure_ns\":4000000,\"iso\":200,\"skew_ns\":null,"
            + "\"duration_ns\":33333333,\"focus_diopters\":2.22,\"physical_id\":null,\"focal_length_mm\":5.43,"
            + "\"lens_state\":\"stationary\",\"intrinsic\":[3125.0,3125.0,2040.0,1530.0,0.0],\"lens_position\":null}"
        XCTAssertEqual(frame.json.text, line)
        XCTAssertEqual(
            FilmFiles.sidecar(chunk: 1, file: "video_0001.mp4", codec: "video/hevc", size: (3840, 2880), frames: [frame]),
            "{\"chunk\":1,\"file\":\"video_0001.mp4\",\"codec\":\"video/hevc\",\"size\":[3840,2880],\"frames\":[\n" + line + "\n]}\n")
    }

    func testValuesThatAreNotNumbersAreNull() throws {
        var frame = FilmFrame(tsNs: 1)
        frame.focusDiopters = .nan
        frame.focalLengthMm = .infinity
        frame.lensMoving = true
        let o = try object(frame.json.text)
        XCTAssertNil(o["focus_diopters"])
        XCTAssertNil(o["focal_length_mm"])
        XCTAssertEqual(o["lens_state"]?.stringValue, "moving")
    }

    func testRecordsAreFoundByTheNearestTime() {
        var records = FrameRecords()
        for t: Int64 in [300, 100, 200] { records.add(t, FilmFrame(tsNs: t)) }
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records.newest, 300)
        XCTAssertEqual(records.nearest(190, within: 20)?.tsNs, 200)
        XCTAssertNil(records.nearest(150, within: 20))
        records.forget(before: 201)
        XCTAssertEqual(records.count, 1)
    }

    func testChunkNames() {
        XCTAssertEqual(FilmFiles.name("video", 1, "mp4"), "video_0001.mp4")
        XCTAssertEqual(FilmFiles.partName("video_0001.mp4"), ".video_0001.mp4.part")
        XCTAssertTrue(FilmFiles.isFinal("video_0001.mp4"))
        XCTAssertFalse(FilmFiles.isFinal(".video_0001.mp4.part"))
    }
}

// MARK: - JSON

final class JSONParserTests: XCTestCase {
    func testWholeNumbersStayWholeAndKeysKeepTheirOrder() throws {
        let o = try JSON.parse("{\"z\":218388412345678,\"a\":1.0,\"m\":-2e3}")
        XCTAssertEqual(o.objectValue?.keys, ["z", "a", "m"])
        XCTAssertEqual(o["z"]?.intValue, t0)
        XCTAssertNil(o["a"]?.intValue)
        XCTAssertEqual(o["a"]?.doubleValue, 1)
        XCTAssertEqual(o["m"]?.doubleValue, -2000)
    }

    func testStringsAndEscapes() throws {
        let o = try JSON.parse(#"{"s":"a\n\"\\\/\u00b5\ud83d\ude00"}"#)
        XCTAssertEqual(o["s"]?.stringValue, "a\n\"\\/µ😀")
        XCTAssertEqual(JSON.string("a\n\"\u{1}").text, #""a\n\"\u0001""#)
    }

    func testWritingKeepsNullsAndRefusesNonNumbers() {
        XCTAssertEqual(JSON.obj(["a": nil, "b": Double.nan, "c": Float(0.1), "d": [1, 2]]).text, "{\"a\":null,\"b\":null,\"c\":0.1,\"d\":[1,2]}")
    }

    func testWhatIsNotOneValueIsRefused() {
        let deep = String(repeating: "[", count: 70) + String(repeating: "]", count: 70)
        for bad in ["", "{", "[1,", "{\"a\"}", "{} {}", "tru", "1.", "\"abc", "\"\u{1}\"", deep] {
            XCTAssertThrowsError(try JSON.parse(bad), bad)
        }
        XCTAssertThrowsError(try JSON.parse(Data([0x22, 0xFF, 0x22])))
    }
}

// MARK: - Local addresses

final class LocalAddressTests: XCTestCase {
    func testOnlyHttpUrlsOfLocalHostsAreTaken() {
        let ok = [
            "http://192.168.0.10:8000/clock", "http://192.168.1.42", "http://10.0.0.7:8080/", "http://172.16.5.5/poses?max=0",
            "http://169.254.10.1/t", "http://127.0.0.1:4711/clock?a=1&b=2", "http://localhost:9000/clock", "http://host-pc.local/clock",
            "HTTP://192.168.1.42/clock",
        ]
        for url in ok { XCTAssertEqual(LocalAddress.httpURL(url), url, url) }
        let no = [
            "", "192.168.1.42", "192.168.1.42:8000/clock", "https://192.168.1.42/clock", "ftp://192.168.1.42/clock",
            "http://8.8.8.8/clock", "http://172.32.0.1/", "http://192.169.1.1/", "http://example.com/clock", "http://pc.local.example.com/",
            "http://192.168.1.42:0/", "http://192.168.1.42:99999/", "http://192.168.1.42:/clock", "http://192.168.1.42:80a/",
            "http://192.168.1/", "http://192.168.1.256/", "http://user@192.168.1.42/", "http://user:pw@192.168.1.42/",
            "http://192.168.1.42/clock#now", "http://-.local/", "http://.local/", "http://010.8.8.8/", "http://192.168.01.42/",
            " http://192.168.1.42/clock", "http://192.168.1.42/clock ", "http://192.168.1.42/a b", "http://192.168.1.42/ä",
            "http://[::1]/clock", "http://",
        ]
        for url in no { XCTAssertNil(LocalAddress.httpURL(url), url) }
    }
}

// MARK: - IMU files

final class ImuFilesTests: XCTestCase {
    private var dir = URL(fileURLWithPath: NSTemporaryDirectory())

    private let sensors = [
        ImuSensor(kind: 1, name: "Test Gyro", resolution: 0.5, maxRange: 34.5, minDelayUs: 2500),
        ImuSensor(kind: 2, name: "Test Accel", resolution: 0.25, maxRange: 78.5, minDelayUs: 2500),
    ]

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("imu-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { dir.delete() }

    func testThePreambleIsPaddedSoTheRecordsStartAtAMultipleOfEight() {
        // "{}" is 2 bytes: 8 + 4 + 2 = 14, padded with two spaces to 16
        var expected = Data("ESIMU01\n".utf8)
        expected.append(Data([4, 0, 0, 0]))
        expected.append(Data("{}  ".utf8))
        XCTAssertEqual(ImuFiles.preamble("{}"), expected)
        // 8 + 4 + 4 = 16 already: no padding
        XCTAssertEqual(ImuFiles.preamble("{\"\"}").count, 16)
    }

    func testTheHeaderHasTheContractsKeys() throws {
        let h = try object(ImuFiles.header(chunk: 3, requestedHz: 200, sensors: sensors, dropped: 7).text)
        XCTAssertEqual(h["schema"]?.stringValue, "easyscanner.imu.v1")
        XCTAssertEqual(h["chunk"]?.intValue, 3)
        XCTAssertEqual(h["clock"]?.stringValue, "boottime")
        XCTAssertEqual(h["requested_hz"]?.intValue, 200)
        XCTAssertEqual(h["camera_timestamp_source"]?.stringValue, "realtime")
        XCTAssertEqual(h["boot_minus_mono_ns"]?.intValue, 0)
        XCTAssertEqual(h["dropped"]?.intValue, 7)
        let s = try XCTUnwrap(h["sensors"]?.arrayValue)
        XCTAssertEqual(s.map { $0["kind"]?.intValue }, [1, 2])
        XCTAssertEqual(s.first?["resolution"]?.doubleValue, 0.5)
        XCTAssertEqual(s.first?["min_delay_us"]?.intValue, 2500)
    }

    func testAChunkIsWrittenAsItsPreambleAndTwentyFourByteRecords() throws {
        let sensors = self.sensors
        let header: (Int) -> JSON = { ImuFiles.header(chunk: $0, requestedHz: 200, sensors: sensors, dropped: 0) }
        let files = ImuChunks(dir: dir, chunkNs: 5_000_000_000, header: header)
        try files.add(MotionBatch(kind: 1, ts: [1_000_000_000], xyz: [0.5, -0.25, 1.0]))
        try files.add(MotionBatch(kind: 2, ts: [1_000_000_000], xyz: [0, 9.75, -0.125]))
        try files.drained()
        XCTAssertEqual(dir.entries.map(\.lastPathComponent), [".imu_0001.bin.part"])
        try files.close()
        XCTAssertEqual(dir.entries.map(\.lastPathComponent), ["imu_0001.bin"])
        XCTAssertEqual(files.chunks, 1)
        XCTAssertEqual(files.samples, 2)
        var expected = ImuFiles.preamble(header(1).text)
        expected.append(le {
            for (kind, v) in [(UInt32(1), [Float(0.5), -0.25, 1.0]), (2, [0, 9.75, -0.125])] {
                $0.i64(1_000_000_000)
                $0.u32(kind)
                for f in v { $0.f32(f) }
            }
        })
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("imu_0001.bin")), expected)
    }

    func testNoFileWithoutASample() throws {
        let files = ImuChunks(dir: dir, chunkNs: 1_000_000_000, header: { _ in JSON.obj([:]) })
        try files.drained()
        try files.close()
        XCTAssertEqual(files.chunks, 0)
        XCTAssertTrue(dir.entries.isEmpty)
    }
}

final class ListenOnTests: XCTestCase {
    private let all = [
        NetworkInterface(name: "bridge100", kind: .hotspot, ip: "172.20.10.1"),
        NetworkInterface(name: "en0", kind: .wifi, ip: "192.168.1.20"),
        NetworkInterface(name: "en2", kind: .wired, ip: "169.254.7.7"),
        NetworkInterface(name: "utun4", kind: .vpn, ip: "100.101.1.2"),
    ]

    func testKinds() {
        XCTAssertEqual(LocalAddress.kind("en0"), .wifi)
        XCTAssertEqual(LocalAddress.kind("en3"), .wired)
        XCTAssertEqual(LocalAddress.kind("bridge100"), .hotspot)
        XCTAssertEqual(LocalAddress.kind("utun4"), .vpn)
        XCTAssertNil(LocalAddress.kind("pdp_ip0"))
        XCTAssertNil(LocalAddress.kind("awdl0"))
    }

    func testAddresses() {
        XCTAssertEqual(LocalAddress.addresses(.automatic, of: all), ["192.168.1.20"])
        XCTAssertEqual(LocalAddress.addresses(.automatic, of: all.filter { $0.kind != .wifi }), ["172.20.10.1"])
        XCTAssertEqual(LocalAddress.addresses(.automatic, of: all.filter { $0.kind == .vpn }), [])
        XCTAssertEqual(LocalAddress.addresses(.wifi, of: all), ["192.168.1.20"])
        XCTAssertEqual(LocalAddress.addresses(.vpn, of: all), ["100.101.1.2"])
        XCTAssertEqual(LocalAddress.addresses(.all, of: all).count, 4)
    }

    func testPeers() {
        func admits(_ to: String, _ peer: String, _ on: ListenOn) -> Bool { LocalAddress.admits(to: to, peer: peer, on: on, of: all) }
        XCTAssertTrue(admits("192.168.1.20", "192.168.1.9", .wifi))
        XCTAssertFalse(admits("192.168.1.20", "8.8.8.8", .wifi))
        // everything is served, but strangers only over the VPN
        XCTAssertFalse(admits("192.168.1.20", "8.8.8.8", .all))
        XCTAssertTrue(admits("100.101.1.2", "100.101.1.3", .all))
        XCTAssertTrue(admits("100.101.1.2", "100.101.1.3", .vpn))
        XCTAssertFalse(admits("100.101.1.2", "100.101.1.3", .wifi))
        XCTAssertFalse(admits("10.20.30.40", "10.20.30.41", .all), "an address of no interface that is served")
        XCTAssertTrue(admits("127.0.0.1", "127.0.0.1", .wifi))
    }

    /// The next stream listens on the port of the one just closed.
    func testAPortIsFreeRightAfterTheClose() throws {
        let port = try TCPListener(port: 0).port
        for round in 0..<100 {
            let listener = try XCTUnwrap(try? TCPListener(port: port), "refused in round \(round)")
            let waiting = expectation(description: "accept returned")
            Thread.detachNewThread {
                while let socket = listener.accept() { socket.close() }
                waiting.fulfill()
            }
            if round % 2 == 0 { Thread.sleep(forTimeInterval: 0.002) }
            listener.close()
            // open at once: the thread above may still be on its way out
            let next = try? TCPListener(port: port)
            XCTAssertNotNil(next, "refused right after the close, round \(round)")
            next?.close()
            wait(for: [waiting], timeout: 5)
        }
    }

    func testClockInAVPN() {
        XCTAssertNil(LocalAddress.httpURL("http://100.101.1.3:9000/clock"))
        XCTAssertNotNil(LocalAddress.httpURL("http://100.101.1.3:9000/clock", vpn: true))
        XCTAssertNil(LocalAddress.httpURL("http://100.128.1.3:9000/clock", vpn: true))
        XCTAssertNil(LocalAddress.httpURL("http://100.064.1.3/clock", vpn: true))
    }
}
