import Foundation
import TinyBellCore

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Root daemon entry (LaunchDaemon). DeviceDaemon holds the device state and
// every rule that changes it; this file only starts the servers and tickers:
// the Unix socket for the screen process, HTTP on the LAN (token-protected)
// for the phone, and the background work (timer, schedule, battery, idle).
//
// The TINYBELL_* variables exist for tests on a development Mac. launchd sets
// none of them, so the installed daemon uses the paths below.
//   TINYBELL_HOME    state directory           (default /Library/Application Support/tinybell)
//   TINYBELL_SOCKET  screen socket             (default /var/run/tinybell.sock)
//   TINYBELL_PORT    HTTP port                 (default 8790)
//   TINYBELL_SHOT    screenshot file           (default /Users/Shared/tinybell/shot.jpg)
//   TINYBELL_DRYRUN  1 = log shutdown, sleep, killall and NetControl calls instead of running them;
//                    fail-net = the same, and NetControl calls report failure (tests the "it threw" path)
let environment = ProcessInfo.processInfo.environment
let socketPath = environment["TINYBELL_SOCKET"] ?? "/var/run/tinybell.sock"
let home = environment["TINYBELL_HOME"] ?? "/Library/Application Support/tinybell"
let httpPort: UInt16 = environment["TINYBELL_PORT"].flatMap { UInt16($0) } ?? 8790

func log(_ s: String) { FileHandle.standardError.write(Data("tinybelld: \(s)\n".utf8)) }

// Local, explicit recovery procedure for two invalid policy copies:
// stop the installed LaunchDaemon, then run `tinybelld --recover-policy` as
// root. It archives both damaged files and writes a locked policy requiring a
// parent review. The next authorized parent unlock is a normal durable commit.
if CommandLine.arguments.dropFirst().contains("--recover-policy") {
    guard geteuid() == 0 else {
        log("--recover-policy must be run as root after stopping the LaunchDaemon")
        exit(77)
    }
    let store = PolicyStore(directoryURL: URL(fileURLWithPath: home, isDirectory: true))
    switch store.load() {
    case .recoveryRequired(let reason):
        do {
            let recovered = try store.recoverToLockedPolicy()
            log("policy recovered to locked state revision \(recovered.revision); previous copies archived (\(reason))")
            exit(0)
        } catch {
            log("policy recovery failed: \(error)")
            exit(1)
        }
    case .fresh:
        log("--recover-policy refused: no policy exists")
        exit(2)
    case .existing, .recovered:
        log("--recover-policy refused: a valid policy exists")
        exit(2)
    }
}

// A phone that hangs up in the middle of a response must not kill the daemon.
signal(SIGPIPE, SIG_IGN)

let daemon = DeviceDaemon(home: home,
                          shotPath: environment["TINYBELL_SHOT"] ?? "/Users/Shared/tinybell/shot.jpg",
                          dryRun: ["1", "fail-net"].contains(environment["TINYBELL_DRYRUN"] ?? ""),
                          simulateNetFailure: environment["TINYBELL_DRYRUN"] == "fail-net")

let http = DaemonHTTPServer(port: httpPort)
http.handler = daemon.route

let server = IPCServer(path: socketPath)
server.onCommand = { daemon.apply($0) }

do {
    // DeviceDaemon loaded the durable policy in its initializer. Reconcile
    // schedule ownership before binding either control endpoint.
    daemon.restoreScheduleLocks()
    daemon.restoreNet()
    daemon.publishRoutineAccess()
    try server.start()
    try http.start()
    daemon.startBackground()
    // Away from home: call in to the relay's public address, if one is configured.
    if let raw = try? String(contentsOfFile: home + "/tunnel.url", encoding: .utf8),
       let base = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)), ["https", "http"].contains(base.scheme ?? "") {
        AgentClient(base: base, token: daemon.token, handler: daemon.route).start()
    }
    log("listening on \(socketPath) and :\(httpPort)\(daemon.dryRun ? " (dry run: no shutdown, sleep or network changes)" : "")")
    Thread { http.serve() }.start()
    while true { server.acceptOnce() }
} catch {
    log("\(error)")
    exit(1)
}
