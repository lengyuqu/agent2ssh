import Darwin
import Foundation

struct RemoteDaemonProcessResult: Sendable {
    let exitStatus: Int32
    let stdout: Data
    let stderr: Data
}

struct RemoteDaemonProcessRunner: Sendable {
    private let perform: @Sendable (URL, [String], [String: String], TimeInterval, Data?) throws
        -> RemoteDaemonProcessResult

    init(_ run: @escaping @Sendable (URL, [String], [String: String], TimeInterval) throws
         -> RemoteDaemonProcessResult) {
        perform = { executable, arguments, environment, timeout, _ in
            try run(executable, arguments, environment, timeout)
        }
    }

    init(withInput: @escaping @Sendable (URL, [String], [String: String], TimeInterval, Data?) throws
         -> RemoteDaemonProcessResult) {
        perform = withInput
    }

    func run(_ executable: URL, _ arguments: [String], _ environment: [String: String],
             _ timeout: TimeInterval, input: Data? = nil) throws -> RemoteDaemonProcessResult {
        try perform(executable, arguments, environment, timeout, input)
    }

    // Use separate bounded drains so either stream can be noisy without
    // blocking the helper or writing its diagnostics to a named file.
    static let live = Self(withInput: { executable, arguments, environment, timeout, input in
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw RemoteDaemonIssue.missingHelper
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let inputPipe = input.map { _ in Pipe() }
        if let inputPipe {
            let writer = inputPipe.fileHandleForWriting
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw RemoteDaemonIssue.missingHelper
            }
            process.standardInput = inputPipe
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        let termination = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in termination.signal() }
        do {
            try process.run()
        } catch {
            throw RemoteDaemonIssue.missingHelper
        }

        if let inputPipe, let input {
            let writer = inputPipe.fileHandleForWriting
            DispatchQueue.global(qos: .userInitiated).async {
                defer { try? writer.close() }
                try? writer.write(contentsOf: input)
            }
        }
        let output = RemoteDaemonPipeCapture(stdout, limit: 8 * 1024 * 1024)
        let errors = RemoteDaemonPipeCapture(stderr, limit: 1024 * 1024)
        if termination.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if termination.wait(timeout: .now() + .seconds(1)) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            throw RemoteDaemonIssue.timedOut
        }
        guard let out = output.finish(), let err = errors.finish() else {
            throw RemoteDaemonIssue.unavailable
        }
        return RemoteDaemonProcessResult(exitStatus: process.terminationStatus, stdout: out, stderr: err)
    })
}

private final class RemoteDaemonPipeCapture: @unchecked Sendable {
    private let group = DispatchGroup()
    private var captured: Data?

    init(_ pipe: Pipe, limit: Int) {
        let handle = pipe.fileHandleForReading
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                try? handle.close()
                self.group.leave()
            }
            var data = Data()
            var exceededLimit = false
            do {
                while let bytes = try handle.read(upToCount: 64 * 1024), !bytes.isEmpty {
                    if data.count + bytes.count > limit {
                        exceededLimit = true
                    } else if !exceededLimit {
                        data.append(bytes)
                    }
                }
                self.captured = exceededLimit ? nil : data
            } catch {
                return
            }
        }
    }

    func finish() -> Data? {
        guard group.wait(timeout: .now() + .seconds(2)) == .success else { return nil }
        return captured
    }
}
