import Foundation
import TinyBellCore

// tinybell-relay <tokenFile> <phonePageDir> [<daemonURL> <daemonTokenFile> [<telegramBridge>]]
//   WebSocket on 0.0.0.0:8898 (path /ws, role and token in the query),
//   phone page on 127.0.0.1:8897. Protocol: docs/intercom-protocol.md.
//   With <daemonURL> (such as http://127.0.0.1:18790) and <daemonTokenFile> the page listener also
//   proxies the phone's Mac-control calls to that daemon: GET /api/state, POST /api/cmd, POST /api/voice
//   (up to 2 MiB), GET /api/history and GET /api/shot. The phone sends the relay token, the relay adds
//   the daemon token. Without the last two arguments /api answers 503.
//   With the daemon arguments and <telegramBridge> (the path of bridge.py; when the argument is absent,
//   the environment variable TINYBELL_TELEGRAM_BRIDGE) the relay also polls the daemon's /state every
//   15 s and tells the owner on Telegram: the Mac went offline or came back, a new time ask, a new
//   quick reply, a shutdown (Notifier.swift). Without a bridge the notifier stays off.
// Test-only variables (leave them unset in production): TINYBELL_RELAY_WS_PORT and
//   TINYBELL_RELAY_PAGE_PORT run the relay next to a service that already holds 8898;
//   TINYBELL_NOTIFY_SECONDS sets the poll interval.
// Exit codes: 64 bad usage, 78 bad token file, daemon token file or page folder, 1 a listener failed.

func die(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

let args = CommandLine.arguments
guard args.count == 3 || args.count == 5 || args.count == 6 else {
    die("usage: tinybell-relay <tokenFile> <phonePageDir> [<daemonURL> <daemonTokenFile> [<telegramBridge>]]", 64)
}
guard let raw = try? String(contentsOfFile: args[1], encoding: .utf8),
      let token = RelayRules.parseTokenFile(raw) else {
    die("tinybell-relay: token file is missing or empty: \(args[1])", 78)
}
var isFolder: ObjCBool = false
guard FileManager.default.fileExists(atPath: args[2], isDirectory: &isFolder), isFolder.boolValue else {
    die("tinybell-relay: page folder not found: \(args[2])", 78)
}

// The phone's Mac-control calls go to the child Mac's daemon. daemonBase() refuses a URL with
// credentials, so the URL may be logged; the tokens are never printed.
var daemon: DaemonProxy?
if args.count >= 5 {                       // 5: daemon only, 6: daemon and the Telegram bridge
    guard let base = RelayRules.daemonBase(from: args[3]) else {
        die("tinybell-relay: daemon URL must look like http://host:8790 (http or https, no credentials, no path)", 64)
    }
    guard let rawDaemon = try? String(contentsOfFile: args[4], encoding: .utf8),
          let daemonToken = RelayRules.parseTokenFile(rawDaemon) else {
        die("tinybell-relay: daemon token file is missing or empty: \(args[4])", 78)
    }
    daemon = DaemonProxy(base: base, token: daemonToken)
    FileHandle.standardError.write(Data("tinybell-relay: phone API forwards to \(base.absoluteString)\n".utf8))
} else {
    FileHandle.standardError.write(Data("tinybell-relay: phone API off (no daemon given), /api answers 503\n".utf8))
}
// Relay.swift builds the PageServer, so the settings travel by a static set before start().
PageServer.phoneAPI = PhoneAPI(relayToken: token, daemon: daemon)
// Owner's choice (2026-11-04): TINYBELL_NO_KEY=1 lets the phone page and the parent walkie-talkie in
// without the relay token. The child's Mac (child role, /agent/*) still needs its own token.
PageServer.noKey = ProcessInfo.processInfo.environment["TINYBELL_NO_KEY"] == "1"
if PageServer.noKey { FileHandle.standardError.write(Data("tinybell-relay: no key for the phone (TINYBELL_NO_KEY=1)\n".utf8)) }

// The ports are fixed by the protocol. The two variables exist only so a test can run
// next to another service that already holds 8898; leave them unset in production.
func port(_ name: String, default fallback: UInt16) -> UInt16 {
    guard let text = ProcessInfo.processInfo.environment[name] else { return fallback }
    guard let value = UInt16(text), value > 0 else { die("tinybell-relay: \(name) must be a port number", 64) }
    return value
}

func seconds(_ name: String, default fallback: Double) -> Double {
    guard let text = ProcessInfo.processInfo.environment[name] else { return fallback }
    guard let value = Double(text), value >= 0.5, value <= 3600 else {
        die("tinybell-relay: \(name) must be a number of seconds from 0.5 to 3600", 64)
    }
    return value
}

func nonEmpty(_ text: String?) -> String? {
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}

let notifyInterval = seconds("TINYBELL_NOTIFY_SECONDS", default: TelegramNotifier.defaultSeconds)   // checked before anything binds
let relay = Relay(token: token, pageDir: URL(fileURLWithPath: args[2], isDirectory: true),
                  wsPort: port("TINYBELL_RELAY_WS_PORT", default: RelayRules.webSocketPort),
                  pagePort: port("TINYBELL_RELAY_PAGE_PORT", default: RelayRules.pagePort))
relay.start()

// The Telegram notifier needs the daemon (it polls /state) and the bridge script. When either is missing
// the relay still runs, the notifier stays off, and one line says why. Nothing here sends a message.
var notifier: TelegramNotifier?
let bridgePath = nonEmpty(args.count == 6 ? args[5] : nil)
    ?? nonEmpty(ProcessInfo.processInfo.environment["TINYBELL_TELEGRAM_BRIDGE"])
if let bridgePath = bridgePath {
    var bridgeIsFolder: ObjCBool = false
    if daemon == nil {
        FileHandle.standardError.write(Data("tinybell-relay: telegram notifier off (it needs <daemonURL> and <daemonTokenFile>)\n".utf8))
    } else if !FileManager.default.fileExists(atPath: bridgePath, isDirectory: &bridgeIsFolder) || bridgeIsFolder.boolValue {
        FileHandle.standardError.write(Data("tinybell-relay: telegram notifier off (bridge file not found: \(bridgePath))\n".utf8))
    } else if let daemon = daemon {
        notifier = TelegramNotifier(daemon: daemon, bridge: bridgePath, interval: notifyInterval)
        notifier?.start()
        FileHandle.standardError.write(Data(("tinybell-relay: telegram notifier on, every \(String(format: "%g", notifyInterval)) s, "
            + "bridge \(bridgePath), instance \(RelayRules.telegramInstance)\n").utf8))
    }
} else {
    FileHandle.standardError.write(Data(("tinybell-relay: telegram notifier off (no bridge: give it as the 5th argument "
        + "or set TINYBELL_TELEGRAM_BRIDGE)\n").utf8))
}
dispatchMain()
