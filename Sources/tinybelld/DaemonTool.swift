import Foundation

/// Runs the system tools the daemon needs (pmset, ioreg, shutdown, stat ...).
/// Always an absolute path and an argument list, never a shell, so nothing
/// that came from the phone can reach a command line.
enum DaemonTool {
    struct Result {
        var status: Int32?        // nil: the tool was still running when the wait ended
        var output: String        // stdout, only when `capture` was set
        var succeeded: Bool { status == 0 }
    }

    /// Start `path`, wait up to `timeout` seconds. With `killOnTimeout` a tool
    /// that overruns is terminated; without it the tool is left running (a
    /// delayed `shutdown` must outlive this call). Nil when it cannot start.
    /// Output is captured only on request: a tool that forks must not inherit
    /// a pipe we would then wait on.
    @discardableResult
    static func run(_ path: String, _ args: [String], capture: Bool = false,
                    timeout: TimeInterval = 15, killOnTimeout: Bool = true) -> Result? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = capture ? pipe : FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            log("cannot run \(path): \(error)")
            return nil
        }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        if killOnTimeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog) }
        var data = Data()
        if capture { data = pipe.fileHandleForReading.readDataToEndOfFile() }
        // After a kill the termination handler still fires, so allow a short grace period.
        let finished = exited.wait(timeout: .now() + (killOnTimeout ? timeout + 5 : timeout)) == .success
        watchdog.cancel()
        return Result(status: finished ? process.terminationStatus : nil,
                      output: String(decoding: data, as: UTF8.self))
    }
}

/// Read a regular file without following a symlink, at most `maxBytes`. The
/// daemon runs as root and some paths sit in places the child can write to,
/// so a planted symlink must not turn into "send this root-only file".
func readRegularFile(_ path: String, maxBytes: Int) -> Data? {
    let fd = open(path, O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
          info.st_size >= 0, Int(info.st_size) <= maxBytes else { return nil }
    return handle.readData(ofLength: Int(info.st_size))
}
