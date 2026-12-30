import Foundation

enum FilePath {
    static func join(_ directory: String, _ name: String) -> String {
        directory.hasSuffix("/") ? directory + name : directory + "/" + name
    }

    static func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    static func localInsertion(_ path: String, shell: String?, changeDirectory: Bool) -> String? {
        guard let quoted = shellQuoted(path) else { return nil }
        if shell?.lowercased() == "pwsh" {
            let literal = "'" + path.replacingOccurrences(of: "'", with: "''") + "'"
            return (changeDirectory ? "Set-Location -LiteralPath " : "") + literal
        }
        return (changeDirectory ? "cd " : "") + quoted
    }

    static func shellQuoted(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }) else { return nil }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// OSC 7 messages can straddle WebSocket packets and can end with BEL or ST.
/// Only the explicit file URL in OSC 7 supplies a working directory.
struct TerminalDirectoryParser {
    struct Report: Equatable {
        let authority: String
        let path: String

        /// Only a hint for explicit navigation. Recheck accessibility on use.
        var localDirectory: URL? {
            guard authority.isEmpty || authority == "localhost"
                    || authority == ProcessInfo.processInfo.hostName.lowercased(),
                  !path.hasPrefix("//") else { return nil }
            let files = FileManager.default
            var directory: ObjCBool = false
            guard files.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
                  files.isReadableFile(atPath: path), files.isExecutableFile(atPath: path) else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    private(set) var report: Report?
    private enum State { case text, escape, osc, oscEscape, skip, skipEscape, string, stringEscape }
    private var state = State.text
    private var message = [UInt8]()
    private static let maximumLength = 8_192

    mutating func consume(_ bytes: Data) -> String? {
        var newest: String?
        for byte in bytes {
            switch state {
            case .text:
                if byte == 27 { state = .escape }
            case .escape:
                switch byte {
                case 93: message.removeAll(keepingCapacity: true); state = .osc  // ]
                case 80, 88, 94, 95: state = .string  // DCS, SOS, PM, APC
                case 27: break
                default: state = .text
                }
            case .osc:
                switch byte {
                case 7: if let path = finish() { newest = path }
                case 27: state = .oscEscape
                case 24, 26: state = .text
                default:
                    // A partial, cancelled or malformed replacement must revoke the old hint.
                    if message.count == 1, message.first == 55, byte == 59 { report = nil }
                    if message.count == Self.maximumLength { state = .skip }
                    else { message.append(byte) }
                }
            case .oscEscape:
                if byte == 92 {
                    if let path = finish() { newest = path }
                } else { state = .skip }
            case .skip:
                if byte == 7 || byte == 24 || byte == 26 { state = .text }
                else if byte == 27 { state = .skipEscape }
            case .skipEscape:
                state = byte == 92 ? .text : .skip
            case .string:
                if byte == 24 || byte == 26 { state = .text }
                else if byte == 27 { state = .stringEscape }
            case .stringEscape:
                state = byte == 92 ? .text : .string
            }
        }
        return newest
    }

    private mutating func finish() -> String? {
        state = .text
        guard let command = String(bytes: message, encoding: .utf8), command.hasPrefix("7;file://"),
              let url = URLComponents(string: String(command.dropFirst(2)), encodingInvalidCharacters: false),
              url.scheme == "file", url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil,
              FilePath.shellQuoted(url.path) != nil else { return nil }
        // URLComponents drops an empty port. Compare the raw authority too, so
        // "localhost:" and escaped host names cannot become local hints.
        let authority = command.dropFirst("7;file://".count).prefix { $0 != "/" }
        if String(authority) == url.percentEncodedHost, !authority.contains("%") {
            report = Report(authority: authority.lowercased(), path: url.path)
        }
        return url.path
    }
}
