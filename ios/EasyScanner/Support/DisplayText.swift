import Foundation

/// A number as a person reads it (a decimal comma in German). Never for files,
/// the wire or logs: those use `fmt`.
func shown(_ format: String, _ args: CVarArg...) -> String {
    String(format: format, locale: Locale.current, arguments: args)
}

/// The app's reasons are English on the wire, in logs and where code checks
/// their beginnings; what a person reads is translated here, at display.
enum DisplayText {
    /// `text` translated line by line where the app knows it, else as it is (the engine's own words).
    static func reason(_ text: String) -> String {
        if text.contains("\n") {
            return text.split(separator: "\n", omittingEmptySubsequences: false).map { reason(String($0)) }.joined(separator: "\n")
        }
        return camera(text) ?? stream(text) ?? engine(text) ?? text
    }

    /// One of the hosted mode's "Not yet matching" words.
    static func settleIssue(_ issue: String) -> String {
        switch issue {
        case "no frame yet": return String(localized: "no frame yet")
        case "exposure": return String(localized: "exposure")
        case "iso": return "ISO"
        case "focus": return String(localized: "focus")
        case "lens moving": return String(localized: "lens moving")
        default: return issue
        }
    }

    // MARK: Camera

    private static func camera(_ text: String) -> String? {
        exactCamera(text) ?? failedCamera(text) ?? hostedCamera(text)
    }

    private static func exactCamera(_ text: String) -> String? {
        switch text {
        case "no camera permission": return String(localized: "no camera permission")
        case "cannot open the camera: it takes no input": return String(localized: "cannot open the camera: it takes no input")
        case "cannot configure the camera: it takes no video output": return String(localized: "cannot configure the camera: it takes no video output")
        case "the camera was interrupted": return String(localized: "the camera was interrupted")
        case "the camera was taken by another app": return String(localized: "the camera was taken by another app")
        case "the camera is not available beside another app": return String(localized: "the camera is not available beside another app")
        case "the camera stopped: the phone is too hot": return String(localized: "the camera stopped: the \(DeviceName.current) is too hot")
        case "the phone is too hot: the camera slows down or stops": return String(localized: "the \(DeviceName.current) is too hot: the camera slows down or stops")
        case "no still stream": return String(localized: "no still stream")
        case "camera not ready": return String(localized: "camera not ready")
        case "the camera is not ready for a photograph": return String(localized: "the camera is not ready for a photograph")
        case "the camera closed before the photograph came": return String(localized: "the camera closed before the photograph came")
        case "the camera gave no JPEG": return String(localized: "the camera gave no JPEG")
        case "the photograph has no timestamp": return String(localized: "the photograph has no timestamp")
        case "the camera could not meter: it does not answer": return String(localized: "the camera could not meter: it does not answer")
        case "the camera did not take the profile: it does not answer": return String(localized: "the camera did not take the profile: it does not answer")
        case "the camera reports no frame": return String(localized: "the camera reports no frame")
        case "the camera reports no focus distance": return String(localized: "the camera reports no focus distance")
        case "a stream is open: the profile cannot change until it is closed": return String(localized: "a stream is open: the profile cannot change until it is closed")
        default: return nil
        }
    }

    private static func failedCamera(_ text: String) -> String? {
        if let rest = part(text, after: "cannot open the camera: ") {
            return String(localized: "cannot open the camera: \(rest)")
        }
        if let rest = part(text, after: "cannot configure the camera: ") {
            return String(localized: "cannot configure the camera: \(rest)")
        }
        if let rest = part(text, after: "camera error: ") {
            return String(localized: "camera error: \(rest)")
        }
        if let rest = part(text, after: "camera settings failed: ") {
            return String(localized: "camera settings failed: \(rest)")
        }
        if let rest = part(text, after: "cannot focus: ") {
            return String(localized: "cannot focus: \(rest)")
        }
        if let rest = part(text, after: "still capture failed: ") {
            return String(localized: "still capture failed: \(rest)")
        }
        if let rest = part(text, after: "photo not written: ") {
            return String(localized: "photo not written: \(rest)")
        }
        if let size = part(text, after: "the camera cannot stream ") {
            return String(localized: "the camera cannot stream \(size)")
        }
        if let size = part(text, after: "the camera cannot add photos to a ", before: " video") {
            return String(localized: "the camera cannot add photos to a \(size) video")
        }
        if let size = part(text, after: "the camera offers no photo size with the shape of a ", before: " video") {
            return String(localized: "the camera offers no photo size with the shape of a \(size) video")
        }
        if let number = part(text, after: "the camera delivered no photograph within ", before: " ms") {
            return String(localized: "the camera delivered no photograph within \(number) ms")
        }
        if let name = part(text, after: "camera ", before: " is not there") {
            return String(localized: "camera \(name) is not there")
        }
        return nil
    }

    private static func hostedCamera(_ text: String) -> String? {
        if let number = part(text, after: "autofocus did not finish within ", before: " ms: the lens is still moving") {
            return String(localized: "autofocus did not finish within \(number) ms: the lens is still moving")
        }
        if let rest = part(text, after: "the camera did not settle on the profile within "), let cut = rest.range(of: " ms: ") {
            let number = String(rest[..<cut.lowerBound])
            let list = rest[cut.upperBound...].components(separatedBy: ", ").map { settleIssue($0) }.joined(separator: ", ")
            return String(localized: "the camera did not settle on the profile within \(number) ms: \(list)")
        }
        if let what = part(text, after: "busy: ", before: " in progress") {
            return String(localized: "busy: \(what) in progress")
        }
        if let name = part(text, after: "camera ", before: " has no manual exposure control") {
            return String(localized: "camera \(name) has no manual exposure control")
        }
        if let name = part(text, after: "camera ", before: " has autofocus but no manual focus control") {
            return String(localized: "camera \(name) has autofocus but no manual focus control")
        }
        if let rest = part(text, after: "camera is ") {
            let cut = rest.range(of: ": ")
            let word = cut.map { String(rest[..<$0.lowerBound]) } ?? rest
            let state: String
            switch word {
            case "opening": state = String(localized: "Opening")
            case "ready": state = String(localized: "Ready")
            case "error": state = String(localized: "Error")
            case "closed": state = String(localized: "Closed")
            default: return nil
            }
            let head = String(localized: "camera is \(state)")
            guard let cut else { return head }
            return head + ": " + reason(String(rest[cut.upperBound...]))
        }
        return nil
    }

    // MARK: Stream and network

    private static func stream(_ text: String) -> String? {
        exactStream(text) ?? dialing(text) ?? session(text)
    }

    private static func exactStream(_ text: String) -> String? {
        switch text {
        case "no PC address is set": return String(localized: "no PC address is set")
        case "the connection was closed": return String(localized: "the connection was closed")
        case "connection timed out": return String(localized: "connection timed out")
        case "the host closed the connection without END": return String(localized: "the host closed the connection without END")
        case "the connection ended before the host's HELLO": return String(localized: "the connection ended before the host's HELLO")
        case "the stream is closing": return String(localized: "the stream is closing")
        case "another host is connected to this stream": return String(localized: "another host is connected to this stream")
        case "a new connection took its place": return String(localized: "a new connection took its place")
        case "lost": return String(localized: "lost")
        case "no connection to the PC": return String(localized: "no connection to the PC")
        case "the PC takes no commands (it runs no engine)": return String(localized: "the PC takes no commands (it runs no engine)")
        default: return nil
        }
    }

    private static func dialing(_ text: String) -> String? {
        if let rest = part(text, after: "cannot reach ", before: ")"), let cut = rest.range(of: " (") {
            let name = String(rest[..<cut.lowerBound])
            let why = reason(String(rest[cut.upperBound...]))
            return String(localized: "cannot reach \(name) (\(why))")
        }
        if let rest = part(text, after: "no connection to the host at "), let cut = rest.range(of: " for "),
           let end = rest.range(of: " s: ", range: cut.upperBound..<rest.endIndex) {
            let name = String(rest[..<cut.lowerBound])
            let number = seconds(String(rest[cut.upperBound..<end.lowerBound]))
            let why = reason(String(rest[end.upperBound...]))
            return String(localized: "no connection to the host at \(name) for \(number) s: \(why)")
        }
        if let value = part(text, after: "no host for ", before: " s") {
            let number = seconds(value)
            return String(localized: "no host for \(number) s")
        }
        if let rest = part(text, after: "cannot resolve ", before: ")"), let cut = rest.range(of: " (") {
            let name = String(rest[..<cut.lowerBound])
            let why = String(rest[cut.upperBound...])
            return String(localized: "cannot resolve \(name) (\(why))")
        }
        if let name = part(text, after: "", before: " does not resolve to an IPv4 address on the local network") {
            return String(localized: "\(name) does not resolve to an IPv4 address on the local network")
        }
        if let name = part(text, after: "", before: " is not an IPv4 address") {
            return String(localized: "\(name) is not an IPv4 address")
        }
        if let name = part(text, after: "", before: " is not a host on the local network") {
            return String(localized: "\(name) is not a host on the local network")
        }
        if let rest = part(text, after: "port ") {
            if let cut = rest.range(of: ": ") {
                let number = String(rest[..<cut.lowerBound])
                let why = String(rest[cut.upperBound...])
                return String(localized: "port \(number): \(why)")
            }
            return String(localized: "port \(rest)")
        }
        return nil
    }

    private static func session(_ text: String) -> String? {
        if let value = part(text, after: "nothing came for ", before: " s") {
            let number = seconds(value)
            return String(localized: "nothing came for \(number) s")
        }
        if let number = part(text, after: "no HELLO within ", before: " ms") {
            return String(localized: "no HELLO within \(number) ms")
        }
        if let rest = part(text, after: "the host refused: ") {
            let why = reason(rest)
            return String(localized: "the host refused: \(why)")
        }
        if let rest = part(text, after: "refused the host: ") {
            let why = reason(rest)
            return String(localized: "refused the host: \(why)")
        }
        if let rest = part(text, after: "the host ended the stream: ") {
            let why = reason(rest)
            return String(localized: "the host ended the stream: \(why)")
        }
        if let rest = part(text, after: "the stream cannot be set up: ") {
            let why = reason(rest)
            return String(localized: "the stream cannot be set up: \(why)")
        }
        if let rest = part(text, after: "the connection to the PC was lost (", before: ")") {
            let why = reason(rest)
            return String(localized: "the connection to the PC was lost (\(why))")
        }
        if let rest = part(text, after: "the stream to the PC is over (", before: ")") {
            let why = reason(rest)
            return String(localized: "the stream to the PC is over (\(why))")
        }
        return nil
    }

    // MARK: Engine

    private static func engine(_ text: String) -> String? {
        switch text {
        case "the engine is not running": return String(localized: "the engine is not running")
        case "calibrate the laser plane first": return String(localized: "calibrate the laser plane first")
        case "the laser plane was fitted with another camera calibration — calibrate it again": return String(localized: "the laser plane was fitted with another camera calibration — calibrate it again")
        case "start the laser-plane calibration first": return String(localized: "start the laser-plane calibration first")
        case "can't fit yet — collect a few more varied tilts": return String(localized: "can't fit yet — collect a few more varied tilts")
        case "the engine gave no reason": return String(localized: "the engine gave no reason")
        default: break
        }
        if let rest = part(text, after: "native core failed to start: ") {
            return String(localized: "native core failed to start: \(rest)")
        }
        if let rest = part(text, after: "refused: ") {
            let why = reason(rest)
            return String(localized: "refused: \(why)")
        }
        return nil
    }

    // MARK: Parts

    /// What stands between `after` and `before`, nil when `text` is not of that form.
    private static func part(_ text: String, after: String, before: String = "") -> String? {
        guard text.count >= after.count + before.count,
              after.isEmpty || text.hasPrefix(after),
              before.isEmpty || text.hasSuffix(before) else { return nil }
        return String(text.dropFirst(after.count).dropLast(before.count))
    }

    /// "10.0" as a person reads it.
    private static func seconds(_ value: String) -> String {
        Double(value).map { shown("%g", $0) } ?? value
    }
}
