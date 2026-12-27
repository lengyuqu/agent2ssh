import Foundation

/// Collects only OSC 52 content between Ghostty's streaming VT boundaries.
/// Ghostty treats the ESC of ST as an end boundary. Keep that candidate until
/// the next byte actually completes the terminator with a backslash.
struct TerminalClipboardOSC {
    static let maxUTF8Bytes = 1_048_576
    private static let maxBase64Bytes = (maxUTF8Bytes + 2) / 3 * 4
    private static let command: [UInt8] = [0x35, 0x32, 0x3B] // 52;
    private enum State { case idle, command, selector, selectorEnd, payload, terminator }

    private var state = State.idle
    private var commandIndex = 0
    private var encoded = Data()
    private var rawBytes = 0
    private var padding = 0

    mutating func start() {
        discard()
        state = .command
    }

    mutating func discard() {
        state = .idle
        encoded = Data()
        rawBytes = 0
        padding = 0
        commandIndex = 0
    }

    mutating func consume(_ bytes: UnsafeBufferPointer<UInt8>) {
        for byte in bytes {
            switch state {
            case .idle, .terminator:
                return
            case .command:
                guard byte == Self.command[commandIndex] else { discard(); return }
                commandIndex += 1
                if commandIndex == Self.command.count { state = .selector }
            case .selector:
                switch byte {
                case 0x3B: state = .payload // empty;
                case 0x63: state = .selectorEnd // c
                default: discard(); return
                }
            case .selectorEnd:
                guard byte == 0x3B else { discard(); return }
                state = .payload
            case .payload:
                rawBytes += 1
                guard rawBytes <= Self.maxBase64Bytes * 2 else { discard(); return }
                switch byte {
                case 0x09...0x0D, 0x20:
                    continue
                case 0x3D:
                    guard padding < 2 else { discard(); return }
                    padding += 1
                case 0x41...0x5A, 0x61...0x7A, 0x30...0x39, 0x2B, 0x2F:
                    guard padding == 0 else { discard(); return }
                default:
                    // Includes the read request "?".
                    discard(); return
                }
                guard encoded.count < Self.maxBase64Bytes else { discard(); return }
                encoded.append(byte)
            }
        }
    }

    mutating func end(bell: Bool, escape: Bool) -> String? {
        guard state == .payload else { discard(); return nil }
        if escape {
            state = .terminator
            return nil
        }
        guard bell else { discard(); return nil }
        return decode()
    }

    mutating func completeTerminator(nextByte: UInt8) -> String? {
        guard state == .terminator else { return nil }
        guard nextByte == 0x5C else { discard(); return nil }
        return decode()
    }

    private mutating func decode() -> String? {
        defer { discard() }
        let remainder = encoded.count % 4
        let addedPadding = (4 - remainder) % 4
        guard remainder != 1, padding + addedPadding <= 2 else { return nil }
        encoded.append(contentsOf: repeatElement(0x3D, count: addedPadding))
        guard let decoded = Data(base64Encoded: encoded), decoded.count <= Self.maxUTF8Bytes else { return nil }
        return String(data: decoded, encoding: .utf8)
    }
}
