import Darwin
import Foundation

struct RemoteDaemonProcessResult: Sendable {
    let exitStatus: Int32
    let stdout: Data
    let stderr: Data
}

struct RemoteDaemonProcessRunner: Sendable {
    let run: @Sendable (URL, [String], [String: String], TimeInterval) throws -> RemoteDaemonProcessResult

    // Use separate bounded drains so either stream can be noisy without
    // blocking the helper or writing its diagnostics to a named file.
    static let live = Self { executable, arguments, environment, timeout in
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw RemoteDaemonIssue.missingHelper
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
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
    }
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
