import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// The video encoder: VideoToolbox compresses the camera's frames, and what
/// comes out goes into MP4 chunks with their sidecars (docs/HOSTED.md, "Film
/// format") and/or, as Annex B access units, to a live stream. A frame's
/// presentation time is its `ts_ns / 1000`, µs, absolute; the MP4 keeps it by
/// an empty edit before the first sample, as the host's own writer does.
final class FilmEncoder: @unchecked Sendable {
    struct Setup {
        var size: FrameSize
        /// "video/hevc" or "video/avc".
        var codec: String
        var encoder: String
        var bitrate: Int
        var bitrateMode: String
        var quality: Int?
        var lowLatency: Bool
    }

    let setup: Setup

    private static let timescale: CMTimeScale = 1_000_000
    private static let waitSeconds = 10
    private static let startCode: [UInt8] = [0, 0, 0, 1]

    /// Set by any thread, read by the frames'.
    private struct Input {
        var muxing = false
        var sink: (any StreamVideoSink)?
        var forceKey = true
        var colored = false
        var quit = false
        var records: [Int64: FilmFrame] = [:]
    }

    /// The chunk being written; on `queue`.
    private struct Chunk {
        var number: Int
        var startUs: Int64
        var writer: AVAssetWriter
        var input: AVAssetWriterInput
        var part: URL
        var frames: [FilmFrame]
    }

    /// What a compression session is made of, to make another one.
    private struct Recipe {
        var type: CMVideoCodecType
        var lowLatency: Bool
        var size: FrameSize
        var fps: Int
        var keyFrameS: Int
        var bitrate: Int
        var constantQuality: Bool
    }

    /// Sessions made anew in a row without one frame out before it is given up.
    private static let maxRebuilds = 3

    private let fps: Int
    private let recipe: Recipe
    private let compression: Locked<VTCompressionSession>
    /// The system took the session away (the app was in the background).
    private let lost = Locked(false)
    private let rebuilds = Locked(0)
    /// Filming, and whether the camera's stop paused it.
    private let run = Locked<(filming: Bool, held: Bool)>((false, false))
    /// Each stretch filmed, start and end on the host clock; no end while it runs.
    private let spans = Locked<[(start: Int64, end: Int64?)]>([])
    private let queue = DispatchQueue(label: "film-encoder", qos: .userInitiated)
    private let input = Locked(Input())
    private let failureText = Locked<String?>(nil)
    private let frameCount = Locked(0)
    private let chunkCount = Locked(0)
    private let colorText = Locked<String?>(nil)

    // on `queue`
    private var dir: URL?
    private var chunkUs: Int64 = 5_000_000
    private var chunk: Chunk?
    /// The number of the last chunk begun.
    private var number = 0
    /// Frames before this are not filmed; `max` while paused.
    private var fromUs = Int64.max
    private var firstFrame: Latch?
    private var sentConfig: Data?

    init(size: FrameSize, fps: Int, bitrate: Int, mode: String, codec: String?, keyFrameS: Int, lowLatency: Bool) throws {
        let types: [CMVideoCodecType] = codec == "hevc" ? [kCMVideoCodecType_HEVC]
            : codec == "avc" ? [kCMVideoCodecType_H264] : [kCMVideoCodecType_HEVC, kCMVideoCodecType_H264]
        var chosen: Recipe?
        var made: (session: VTCompressionSession, quality: Bool)?
        var last: OSStatus = noErr
        // the low-latency rate control has no constant quality
        let lowChoices = lowLatency && mode != FilmFiles.cq ? [true, false] : [false]
        search: for type in types {
            for wantLow in lowChoices {
                let r = Recipe(type: type, lowLatency: wantLow, size: size, fps: max(1, fps), keyFrameS: keyFrameS,
                               bitrate: bitrate, constantQuality: mode == FilmFiles.cq)
                let result = Self.makeSession(r)
                if let session = result.session {
                    chosen = r
                    made = (session, result.quality)
                    break search
                }
                last = result.status
            }
        }
        guard let chosen, let made else {
            throw HostedCameraError(description: "no encoder takes a \(codec ?? "hevc or avc") video of \(size) (\(last))")
        }
        let hevc = chosen.type == kCMVideoCodecType_HEVC
        recipe = chosen
        compression = Locked(made.session)
        self.fps = max(1, fps)
        let name = (hevc ? "VideoToolbox HEVC" : "VideoToolbox H.264") + (chosen.lowLatency ? " low-latency" : "")
        setup = Setup(
            size: size, codec: hevc ? "video/hevc" : "video/avc", encoder: name, bitrate: bitrate,
            bitrateMode: made.quality ? FilmFiles.cq : FilmFiles.vbr, quality: made.quality ? 95 : nil,
            lowLatency: chosen.lowLatency)
    }

    private static func makeSession(_ r: Recipe) -> (session: VTCompressionSession?, quality: Bool, status: OSStatus) {
        var spec: [CFString: Any] = [:]
        if r.lowLatency { spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        var made: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(r.size.width), height: Int32(r.size.height), codecType: r.type,
            encoderSpecification: spec.isEmpty ? nil : spec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let session = made else { return (nil, false, status) }
        let hevc = r.type == kCMVideoCodecType_HEVC
        set(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        // no B-frames: the file's order is the order of exposure
        set(session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(session, kVTCompressionPropertyKey_ProfileLevel, hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        set(session, kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: r.fps))
        set(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: max(1, r.fps * r.keyFrameS)))
        set(session, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: r.keyFrameS))
        // the best picture the encoder will give without going lossless
        var quality = false
        if r.constantQuality, set(session, kVTCompressionPropertyKey_Quality, NSNumber(value: 0.95)) {
            quality = true
        } else {
            set(session, kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: r.bitrate))
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return (session, quality, noErr)
    }

    deinit { VTCompressionSessionInvalidate(compression.value) }

    @discardableResult
    private static func set(_ s: VTCompressionSession, _ key: CFString, _ value: CFTypeRef?) -> Bool {
        VTSessionSetProperty(s, key: key, value: value) == noErr
    }

    var failure: String? { failureText.value }
    var frames: Int { frameCount.value }
    var chunks: Int { chunkCount.value }

    var color: JSON { JSON.obj(["range": "full", "standard": colorText.value]) }

    // MARK: Frames in

    /// Encodes the frame when a film or a stream takes it; `f.record` is its record.
    func encode(_ f: CameraFrame) {
        let ptsUs = f.tsNs / 1000
        // before the record is kept: a frame that is not encoded leaves none behind
        guard failure == nil, input.with({ !$0.quit && ($0.muxing || $0.sink != nil) }) else { return }
        if f.size != setup.size {
            fail("the camera went to \(f.size), the film is \(setup.size)")
            return
        }
        if lost.value {
            rebuild()
            // the next frame goes to the new session, as a key frame
            return
        }
        let (take, key, sink, tag) = input.with { s -> (Bool, Bool, (any StreamVideoSink)?, Bool) in
            guard !s.quit, s.muxing || s.sink != nil else { return (false, false, nil, false) }
            let key = s.forceKey
            s.forceKey = false
            let tag = !s.colored
            s.colored = true
            s.records[ptsUs] = f.record
            return (true, key, s.sink, tag)
        }
        guard take else { return }
        if tag { tagColor(f.pixels) }
        sink?.result(f.record)
        let properties: CFDictionary? = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let durationNs = f.record.durationNs ?? 1_000_000_000 / Int64(fps)
        let status = VTCompressionSessionEncodeFrame(
            compression.value, imageBuffer: f.pixels, presentationTimeStamp: CMTime(value: ptsUs, timescale: Self.timescale),
            duration: CMTime(value: durationNs / 1000, timescale: Self.timescale), frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard let self else { return }
            self.queue.async { self.output(status, sample, ptsUs) }
        }
        if status == kVTInvalidSessionErr {
            lost.value = true
        } else if status != noErr {
            fail("the encoder refused a frame (\(status))")
        }
    }

    /// A new session in place of the one the system took (the app was in the
    /// background). Its stream starts over, so the chunk under way ends here.
    private func rebuild() {
        let tries = rebuilds.with { n -> Int in
            n += 1
            return n
        }
        guard tries <= Self.maxRebuilds, let made = Self.makeSession(recipe).session else {
            fail("the encoder was lost and cannot be set up again")
            return
        }
        let old = compression.with { c -> VTCompressionSession in
            let before = c
            c = made
            return before
        }
        VTCompressionSessionInvalidate(old)
        lost.value = false
        input.with {
            $0.forceKey = true
            $0.colored = false
            $0.records = [:]
        }
        // after what the old session still handed over
        queue.async {
            self.sentConfig = nil
            do {
                try self.closeChunk()
            } catch {
                self.fail("the chunk could not be closed: \(error)")
            }
        }
    }

    /// The pictures carry what the camera says of their colours.
    private func tagColor(_ pixels: CVPixelBuffer) {
        let matrix = CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let bt709 = matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
        colorText.value = bt709 ? "bt709" : "bt601"
        let session = compression.value
        Self.set(session, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        Self.set(session, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        Self.set(session, kVTCompressionPropertyKey_YCbCrMatrix,
                 bt709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_601_4)
    }

    // MARK: Film

    /// A film into `dir` begins, paused: nothing is filmed until `resume`.
    func begin(dir: URL, chunkS: Double) throws {
        queue.sync {
            self.dir = dir
            self.chunkUs = Int64(chunkS * 1e6)
            self.number = 0
            self.fromUs = Int64.max
        }
        frameCount.value = 0
        chunkCount.value = 0
        run.value = (false, false)
        spans.value = []
        input.with { $0.muxing = true }
    }

    /// The film goes on with the frames exposed from `fromUs` on, in a new
    /// chunk that begins with a key frame.
    func resume(fromUs: Int64) -> Latch {
        let latch = Latch()
        queue.sync {
            self.fromUs = fromUs
            self.firstFrame = latch
        }
        run.value = (true, false)
        spans.with { all in
            if all.isEmpty || all[all.count - 1].end != nil { all.append((fromUs * 1000, nil)) }
        }
        requestKeyFrame()
        if failure != nil { latch.fire() }
        return latch
    }

    /// The chunk under way gets its final name.
    func pause() {
        run.value = (false, false)
        endSpan()
        VTCompressionSessionCompleteFrames(compression.value, untilPresentationTimeStamp: .invalid)
        queue.sync {
            self.fromUs = Int64.max
            do {
                try self.closeChunk()
            } catch {
                self.fail("the chunk could not be closed: \(error)")
            }
        }
    }

    /// The film is over: the frames still in the encoder go in, the last chunk closes.
    func end() throws {
        run.value = (false, false)
        endSpan()
        VTCompressionSessionCompleteFrames(compression.value, untilPresentationTimeStamp: .invalid)
        // after the frames already on the queue, which go in
        defer { input.with { $0.muxing = false } }
        try queue.sync {
            self.fromUs = Int64.max
            try self.closeChunk()
        }
    }

    /// Each stretch filmed, from start to stop on the host clock
    /// (`run.json`'s `film`); one still running ends now.
    var stretches: [(Int64, Int64)] {
        let now = HostClock.ns()
        return spans.value.map { ($0.start, $0.end ?? now) }
    }

    private func endSpan() {
        spans.with { all in
            if !all.isEmpty, all[all.count - 1].end == nil { all[all.count - 1].end = HostClock.ns() }
        }
    }

    // MARK: The camera's stops

    /// The camera gives no frames for a while (screen hidden, interruption):
    /// a film under way is paused, so that its chunk has its final name. True
    /// when `cameraStarted` will take it up again.
    func cameraStopped() -> Bool {
        if run.value.filming {
            pause()
            run.value = (false, true)
        }
        return run.value.held
    }

    /// A film paused by `cameraStopped`, not yet taken up again.
    var isHeld: Bool { run.value.held }

    /// Frames come again, after a gap: a key frame first, for a film and a stream alike.
    func cameraStarted() {
        if run.value.held { _ = resume(fromUs: HostClock.ns() / 1000) }
        requestKeyFrame()
    }

    /// The camera does not film this any more, and why.
    func refuse(_ why: String) { fail(why) }

    // MARK: Stream

    /// From now on each access unit goes to `sink`; nil stops it.
    func stream(_ sink: (any StreamVideoSink)?) {
        input.with {
            $0.sink = sink
            $0.forceKey = true
        }
        queue.async { self.sentConfig = nil }
    }

    func requestKeyFrame() { input.with { $0.forceKey = true } }

    func quit() {
        input.with {
            $0.quit = true
            $0.muxing = false
            $0.sink = nil
        }
        VTCompressionSessionCompleteFrames(compression.value, untilPresentationTimeStamp: .invalid)
        queue.sync {
            if let c = self.chunk {
                c.writer.cancelWriting()
                c.part.delete()
                self.chunk = nil
            }
        }
    }

    // MARK: On the encoder's queue

    /// Records the first failure; nothing more goes into the film after it.
    private func fail(_ why: String) {
        failureText.with { if $0 == nil { $0 = why } }
        input.with { $0.muxing = false }
        queue.async { self.firstFrame?.fire() }
    }

    private func output(_ status: OSStatus, _ sample: CMSampleBuffer?, _ ptsUs: Int64) {
        let (record, sink, muxing) = input.with { s -> (FilmFrame?, (any StreamVideoSink)?, Bool) in
            (s.records.removeValue(forKey: ptsUs), s.sink, s.muxing)
        }
        if status == kVTInvalidSessionErr {
            lost.value = true
            return
        }
        guard status == noErr else {
            fail("the encoder failed (\(status))")
            return
        }
        // a dropped frame has no sample
        guard let sample, let format = CMSampleBufferGetFormatDescription(sample) else { return }
        rebuilds.value = 0
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        if let sink {
            send(sample, format, key, ptsUs, sink)
            // a stream has no file to count: its frames are the ones sent
            if !muxing { frameCount.with { $0 += 1 } }
        }
        if muxing {
            do {
                try write(sample, format, key, ptsUs, record ?? FilmFrame(tsNs: ptsUs * 1000))
            } catch {
                fail("the film could not be written: \(error)")
                if let c = chunk {
                    c.writer.cancelWriting()
                    c.part.delete()
                    chunk = nil
                }
            }
        }
    }

    private func write(_ sample: CMSampleBuffer, _ format: CMFormatDescription, _ key: Bool, _ ptsUs: Int64, _ record: FilmFrame) throws {
        // a chunk begins at a key frame, and ends at the first one at or after its length
        if let c = chunk {
            if key, ptsUs - c.startUs >= chunkUs {
                try closeChunk()
                try openChunk(format, ptsUs)
            }
        } else {
            guard key, fromUs != Int64.max, ptsUs >= fromUs else { return }
            try openChunk(format, ptsUs)
        }
        guard let c = chunk else { return }
        var waited = 0
        while c.writer.status == .writing, !c.input.isReadyForMoreMediaData, waited < 500 {
            Thread.sleep(forTimeInterval: 0.002)
            waited += 1
        }
        // a writer that has failed takes no append
        guard c.writer.status == .writing, c.input.isReadyForMoreMediaData, c.input.append(sample) else {
            throw HostedCameraError(description: c.writer.error?.localizedDescription ?? "the writer takes no more frames")
        }
        chunk?.frames.append(record)
        frameCount.with { $0 += 1 }
        firstFrame?.fire()
    }

    private func openChunk(_ format: CMFormatDescription, _ ptsUs: Int64) throws {
        guard let dir else { return }
        number += 1
        let part = dir.appending(path: FilmFiles.partName(FilmFiles.name("video", number, "mp4")))
        part.delete()
        let writer = try AVAssetWriter(outputURL: part, fileType: .mp4)
        writer.movieTimeScale = Self.timescale
        let track = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        track.mediaTimeScale = Self.timescale
        track.expectsMediaDataInRealTime = true
        guard writer.canAdd(track) else { throw HostedCameraError(description: "the writer takes no video track") }
        writer.add(track)
        guard writer.startWriting() else {
            throw HostedCameraError(description: writer.error?.localizedDescription ?? "the writer does not start")
        }
        // from zero, so that the samples keep their own times
        writer.startSession(atSourceTime: .zero)
        chunk = Chunk(number: number, startUs: ptsUs, writer: writer, input: track, part: part, frames: [])
    }

    private func closeChunk() throws {
        guard let c = chunk, let dir else { return }
        chunk = nil
        // only a writing writer can be finished: on any other these calls raise
        guard c.writer.status == .writing else {
            c.part.delete()
            throw HostedCameraError(description: c.writer.error?.localizedDescription ?? "the writer stopped before the chunk was finished")
        }
        c.input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        let state = Locked<(finished: Bool, late: Bool)>((false, false))
        c.writer.finishWriting {
            let late = state.with { s -> Bool in
                s.finished = true
                return s.late
            }
            done.signal()
            // nobody waits any more: the chunk still gets its name and sidecar
            if late {
                self.queue.async {
                    if c.writer.status == .completed { try? self.publish(c, dir) }
                }
            }
        }
        if done.wait(timeout: .now() + .seconds(Self.waitSeconds)) != .success {
            let finished = state.with { s -> Bool in
                if !s.finished { s.late = true }
                return s.finished
            }
            // its .part file stays: the writer may still complete it
            if !finished { throw HostedCameraError(description: "the chunk was not finished in time") }
        }
        guard c.writer.status == .completed else {
            c.part.delete()
            throw HostedCameraError(description: c.writer.error?.localizedDescription ?? "the chunk was not finished")
        }
        try publish(c, dir)
    }

    /// A finished chunk gets its final name and its sidecar.
    private func publish(_ c: Chunk, _ dir: URL) throws {
        let name = FilmFiles.name("video", c.number, "mp4")
        try FilmFiles.publish(c.part, name)
        chunkCount.with { $0 += 1 }
        let text = FilmFiles.sidecar(
            chunk: c.number, file: name, codec: setup.codec, size: (setup.size.width, setup.size.height), frames: c.frames)
        try FilmFiles.writeAtomically(dir, FilmFiles.name("video", c.number, "json"), text)
    }

    // MARK: Annex B

    private func send(_ sample: CMSampleBuffer, _ format: CMFormatDescription, _ key: Bool, _ ptsUs: Int64, _ sink: any StreamVideoSink) {
        guard let block = CMSampleBufferGetDataBuffer(sample), let sets = parameterSets(format) else {
            fail("the encoder gave no parameter sets")
            return
        }
        if sets.data != sentConfig {
            sentConfig = sets.data
            sink.codecConfig(sets.data)
        }
        let length = CMBlockBufferGetDataLength(block)
        var bytes = [UInt8](repeating: 0, count: length)
        let copied = bytes.withUnsafeMutableBytes { p -> OSStatus in
            guard let base = p.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base)
        }
        guard copied == noErr else {
            fail("the encoded frame cannot be read")
            return
        }
        var unit = Data(capacity: length + (key ? sets.data.count : 0) + 16)
        if key { unit.append(sets.data) }
        var at = 0
        while at + sets.headerLength <= length {
            var n = 0
            for i in 0..<sets.headerLength { n = n << 8 | Int(bytes[at + i]) }
            at += sets.headerLength
            guard n >= 0, at + n <= length else { break }
            unit.append(contentsOf: Self.startCode)
            unit.append(contentsOf: bytes[at..<at + n])
            at += n
        }
        sink.output(ptsUs: ptsUs, key: key, accessUnit: unit)
    }

    /// VPS, SPS and PPS in Annex B, and the length prefix's size.
    private func parameterSets(_ format: CMFormatDescription) -> (data: Data, headerLength: Int)? {
        let hevc = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
        var out = Data()
        var count = 0
        var header: Int32 = 4
        var index = 0
        repeat {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size,
                    parameterSetCountOut: &count, nalUnitHeaderLengthOut: &header)
            guard status == noErr, let pointer else { return nil }
            out.append(contentsOf: Self.startCode)
            out.append(pointer, count: size)
            index += 1
        } while index < count
        return (out, Int(header))
    }
}
