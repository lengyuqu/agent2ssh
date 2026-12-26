import AppKit
import Darwin
import Foundation
import NativeUpdateKit

// The GUI owns the decision. A closed pipe without a permit means cancellation
// or an unexpected exit. Never replace the app while its old process is alive.
func awaitExit(_ pid: pid_t, permit: URL) throws -> Bool {
    let queue = kqueue()
    guard queue >= 0 else { throw UpdateFailure.installer }
    defer { close(queue) }
    var watch = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC),
                       flags: UInt16(EV_ADD | EV_ONESHOT), fflags: UInt32(NOTE_EXIT),
                       data: 0, udata: nil)
    let observed = kevent(queue, &watch, 1, nil, 0, nil) == 0
    guard observed || errno == ESRCH else { throw UpdateFailure.installer }
    _ = FileHandle.standardInput.readDataToEndOfFile()
    guard FileManager.default.fileExists(atPath: permit.path) else { return false }
    if observed {
        var event = kevent()
        var timeout = timespec(tv_sec: 60, tv_nsec: 0)
        guard kevent(queue, nil, 0, &event, 1, &timeout) == 1,
              event.fflags & UInt32(NOTE_EXIT) != 0 else { throw UpdateFailure.installer }
    }
    return true
}

func launch(_ app: URL, status: String) throws {
    let child = Process()
    child.executableURL = app.appending(path: Application.executable)
    var environment = ProcessInfo.processInfo.environment
    environment["AGENT2SSH_NATIVE_UPDATE_RESULT"] = status
    child.environment = environment
    child.standardInput = FileHandle.nullDevice
    try child.run()
    let deadline = Date().addingTimeInterval(30)
    while child.isRunning && Date() < deadline {
        if let running = NSRunningApplication(processIdentifier: child.processIdentifier),
           running.isFinishedLaunching, running.bundleURL?.resolvingSymlinksInPath().path
            == app.resolvingSymlinksInPath().path {
            print("launched \(status) pid=\(child.processIdentifier) path=\(app.path)")
            return
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    // Do not kill a slow GUI or revert files under a running process.
    if child.isRunning {
        print("launch unconfirmed pid=\(child.processIdentifier) path=\(app.path)")
        return
    }
    throw UpdateFailure.installer
}

func install(_ app: URL, stage: URL) throws {
    let replacement = stage.appending(path: Application.name)
    let installed = try Release(app)
    let feed = try Feed(app, release: installed)
    let bytes = try Data(contentsOf: stage.appending(path: "native-update.json"))
    let manifest = try Manifest.verify(bytes, key: feed.key)
    guard try manifest.release.newer(than: installed),
          try Application.validate(app, expected: installed, feed: feed)
            == Application.validate(replacement, expected: manifest.release, feed: feed)
    else { throw UpdateFailure.invalid }
    try Application.destination(app)
    try Application.exchange(app, replacement)
    do {
        try launch(app, status: "installed")
        print("previous app: \(replacement.path)")
    } catch {
        try Application.exchange(app, replacement)
        throw error
    }
}

let args = CommandLine.arguments
guard args.count == 4, let pid = pid_t(args[1]), pid > 1 else { exit(2) }
let app = URL(fileURLWithPath: args[2])
let stage = URL(fileURLWithPath: args[3])
guard stage.deletingLastPathComponent().path == app.deletingLastPathComponent().path,
      stage.lastPathComponent.hasPrefix(".agent2ssh-update-") else { exit(2) }
let permit = stage.appending(path: "approved")
guard try awaitExit(pid, permit: permit) else {
    exit(0)
}
do {
    try install(app, stage: stage)
} catch {
    print("installation failed: \(error)")
    try launch(app, status: "restored")
    exit(1)
}
