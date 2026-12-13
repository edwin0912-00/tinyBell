import Foundation

// Real internet block and family filter for the child's Mac (docs/features-v2.md,
// "Scope update"). Runs as root inside tinybelld. The agent is visible: both
// features are announced to the child by the screen process, not hidden here.
//
// Internet block
//   A pf anchor "com.tinybell". Its rules come from pfRules(), are written to
//   <support>/pf-anchor.rules and loaded with `pfctl -a com.tinybell -f`. The main
//   ruleset only needs a one-line reference to the anchor; it is added to
//   /etc/pf.conf once (pristine copy: /etc/pf.conf.tinybell.bak) and the kernel is
//   asked whether it knows the reference before every enable.
//   pf is switched on with `pfctl -E` (reference counted). Every token is kept in
//   <support>/pf-tokens and released with `pfctl -X` on disable, so turning the
//   block off never disables pf for something else that enabled it.
//   Only OUTBOUND packets are filtered. Every pass rule is quick and stateless
//   ("no state"), so the LAN (phone control, the relay on the home server, SSH) can always
//   reach this Mac and a state flush never cuts a LAN connection.
//
// Family filter
//   Family DNS (Cloudflare 1.1.1.3 / 1.0.0.3) on every enabled network service
//   (original DNS saved once to <support>/dns-backup.json) plus SafeSearch entries
//   in /etc/hosts between "# tinybell-safesearch begin/end".

enum NetControlError: Error, CustomStringConvertible, LocalizedError {
    case command(tool: String, status: Int32, text: String)
    case timeout(String)
    case io(String)
    case failures([String])

    var description: String {
        switch self {
        case .command(let tool, let status, let text):
            // networksetup reports some failures as "** Error" text with exit 0.
            let head = status == 0 ? "\(tool) reported an error" : "\(tool) failed (exit \(status))"
            return head + (text.isEmpty ? "" : ": \(text)")
        case .timeout(let tool):
            return "\(tool) timed out"
        case .io(let message):
            return message
        case .failures(let list):
            return list.joined(separator: "; ")
        }
    }

    var errorDescription: String? { description }
}

enum NetControl {
    // MARK: - Public API (signatures are the contract with main.swift)

    static func setBlocked(_ on: Bool) throws {
        mutex.lock(); defer { mutex.unlock() }
        if on { try blockOn() } else { try blockOff() }
    }

    static func setFamilyFilter(_ on: Bool) throws {
        mutex.lock(); defer { mutex.unlock() }
        if on { try familyOn() } else { try familyOff() }
    }

    // MARK: - Settings and the test seam

    static let anchorName = "com.tinybell"
    static let filterServers = ["1.1.1.3", "1.0.0.3"]   // Cloudflare for Families: malware + adult
    static let hostsBegin = "# tinybell-safesearch begin"
    static let hostsEnd = "# tinybell-safesearch end"
    static let maxTokens = 8

    static let pfctl = "/sbin/pfctl"
    static let networksetup = "/usr/sbin/networksetup"
    static let dscacheutil = "/usr/bin/dscacheutil"
    static let killall = "/usr/bin/killall"

    struct ToolResult { var status: Int32; var out: String; var err: String }

    /// Everything that touches the machine goes through this value. Production
    /// uses `Env.system`; the scratch harness swaps in a fake runner and temp paths.
    struct Env {
        var run: (_ path: String, _ args: [String], _ timeout: TimeInterval) throws -> ToolResult
        var pfConf: String
        var hosts: String
        var supportDir: String

        static let system = Env(run: NetControl.execute,
                                pfConf: "/etc/pf.conf",
                                hosts: "/etc/hosts",
                                supportDir: "/Library/Application Support/tinybell")
    }

    static var env = Env.system
    private static let mutex = NSLock()

    // MARK: - Block: pure text

    static let lanV4 = ["192.168.0.0/16", "10.0.0.0/8", "172.16.0.0/12", "169.254.0.0/16", "100.64.0.0/10"]
    static let lanV6 = ["fe80::/10", "fc00::/7", "ff00::/8"]

    /// The ruleset loaded into the anchor. Outbound only, quick + stateless
    /// passes first, one final block. Nothing here filters inbound packets.
    static func pfRules() -> String {
        var l: [String] = []
        l.append("# com.tinybell - written by tinybelld; replaced on every enable, flushed on disable.")
        l.append("# Only OUTBOUND packets are filtered, so the LAN (phone control, the relay on the home server,")
        l.append("# SSH) can always reach this Mac. Every pass rule is quick and stateless (no state):")
        l.append("# replies and long-lived LAN connections never depend on the state table.")
        l.append("")
        l.append("# This Mac talking to itself.")
        l.append("pass out quick on lo0 all no state")
        l.append("")
        l.append("# LAN, link-local, and Tailscale (CGNAT 100.64.0.0/10).")
        l.append("pass out quick inet from any to { \(lanV4.joined(separator: ", ")) } no state")
        l.append("# The tunnel to the parent's relay (public HTTPS on port 10000) and the family DNS it resolves with,")
        l.append("# so the phone still reaches this Mac away from home while the internet is blocked.")
        l.append("pass out quick inet proto tcp from any to any port 10000 no state")
        l.append("pass out quick inet proto { udp, tcp } from any to { 1.1.1.3, 1.0.0.3 } port 53 no state")
        l.append("")
        l.append("# Local-link plumbing: DHCP, multicast (mDNS, SSDP), limited broadcast, IGMP.")
        l.append("pass out quick inet proto udp from any port 68 to any port 67 no state")
        l.append("pass out quick inet from any to 224.0.0.0/4 no state")
        l.append("pass out quick inet from any to 255.255.255.255 no state")
        l.append("pass out quick inet proto igmp all no state")
        l.append("")
        l.append("# IPv6 on the local link: link-local, unique-local (Tailscale fd7a::/48 lives")
        l.append("# here), multicast, and ICMPv6 (neighbor discovery).")
        l.append("pass out quick inet6 from any to { \(lanV6.joined(separator: ", ")) } no state")
        l.append("pass out quick inet6 proto icmp6 all no state")
        l.append("")
        l.append("# Everything else would leave for the internet (inet and inet6).")
        l.append("block drop out quick all")
        return l.joined(separator: "\n") + "\n"
    }

    static let pfConfComment = "# tinybell: anchor for the internet block; rules are loaded at runtime by tinybelld"
    static var pfConfAnchorLine: String { "anchor \"\(anchorName)\"" }

    /// True when a non-comment line references the tinybell anchor. Works on
    /// /etc/pf.conf text and on `pfctl -sr` output (`anchor "com.tinybell" all`).
    static func pfConfHasAnchor(_ text: String) -> Bool {
        let quoted = "\"\(anchorName)\""
        for raw in text.components(separatedBy: "\n") {
            var line = raw
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
            line = line.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("anchor") else { continue }
            let rest = line.dropFirst("anchor".count).trimmingCharacters(in: .whitespaces)
            if rest == quoted || rest.hasPrefix(quoted + " ") || rest.hasPrefix(quoted + "\t") { return true }
        }
        return false
    }

    /// The text to write back into pf.conf, or nil when the reference is already there.
    static func pfConfPatched(_ text: String) -> String? {
        if pfConfHasAnchor(text) { return nil }
        var base = text
        if !base.isEmpty && !base.hasSuffix("\n") { base += "\n" }
        return base + pfConfComment + "\n" + pfConfAnchorLine + "\n"
    }

    /// `pfctl -E` prints "Token : 1234..."; the decimal token is what `-X` needs.
    static func parsePfToken(_ text: String) -> String? {
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("token"), let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty, value.allSatisfy({ ("0"..."9").contains($0) }) { return value }
        }
        return nil
    }

    // MARK: - Block: flows

    private static func blockOn() throws {
        try ensureDirectory(env.supportDir)
        let rulesPath = env.supportDir + "/pf-anchor.rules"
        try writeAtomic(Data(pfRules().utf8), to: rulesPath, mode: 0o644)

        // The main ruleset must know the anchor, or the rules below would never run.
        try ensureAnchorReference()

        // `pfctl -f` parses the whole file first and loads it in one transaction:
        // a syntax error leaves the anchor as it was and pf is not enabled yet.
        try tool(pfctl, ["-a", anchorName, "-f", rulesPath])
        do {
            let loaded = try tool(pfctl, ["-a", anchorName, "-sr"]).out
            guard loaded.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("block") }) else {
                throw NetControlError.io("pf anchor \(anchorName) is empty after loading \(rulesPath)")
            }
            try enablePF()
        } catch {
            // Rules that stay loaded would switch on by themselves the day something else
            // enables pf, while the daemon reports "not blocked". Take them out again.
            _ = try? tool(pfctl, ["-a", anchorName, "-F", "all"], allowFail: true)
            throw error
        }

        // Connections that already have a state would survive the new rules. LAN
        // traffic is stateless, so flushing the table cuts only the internet.
        let flushed = try tool(pfctl, ["-F", "states"], allowFail: true)
        if flushed.status != 0 { note("pfctl -F states failed (exit \(flushed.status)): \(trim(flushed.err))") }
    }

    private static func blockOff() throws {
        // Must succeed: if the anchor is still loaded, the block is still on.
        try tool(pfctl, ["-a", anchorName, "-F", "all"])
        // Release only our own enable references. pf stays on while anyone else holds one.
        for token in readTokens() {
            let released = try tool(pfctl, ["-X", token], allowFail: true)
            if released.status != 0 { note("pfctl -X \(token): \(trim(released.err)) (stale token, ignored)") }
        }
        try? FileManager.default.removeItem(atPath: tokenPath())
        try? FileManager.default.removeItem(atPath: env.supportDir + "/pf-anchor.rules")
    }

    /// Adds `anchor "com.tinybell"` to /etc/pf.conf if it is missing (pristine copy
    /// first), then makes sure the KERNEL's main ruleset has it too.
    private static func ensureAnchorReference() throws {
        guard let original = FileManager.default.contents(atPath: env.pfConf) else {
            throw NetControlError.io("cannot read \(env.pfConf)")
        }
        guard let text = String(data: original, encoding: .utf8) else {
            throw NetControlError.io("\(env.pfConf) is not valid UTF-8; left untouched")
        }
        var fileChanged = false
        if let patched = pfConfPatched(text) {
            try writeAtomic(original, to: env.pfConf + ".tinybell.bak", mode: 0o644)
            try writeAtomic(Data(patched.utf8), to: env.pfConf, mode: 0o644)
            fileChanged = true
        }
        let kernelRules = try tool(pfctl, ["-sr"]).out
        if fileChanged || !pfConfHasAnchor(kernelRules) {
            // Same load the system does at boot (com.apple.pfctl). Only needed once, or
            // after an OS update restored a pristine pf.conf.
            try tool(pfctl, ["-f", env.pfConf])
            let after = try tool(pfctl, ["-sr"]).out
            guard pfConfHasAnchor(after) else {
                throw NetControlError.io("main pf ruleset still lacks anchor \(anchorName) after loading \(env.pfConf)")
            }
        }
    }

    /// `pfctl -E` and keep the token. Tokens pile up one per call (capped); disable
    /// releases them all, so the count always returns to what it was.
    private static func enablePF() throws {
        let enabled = try tool(pfctl, ["-E"], allowFail: true)
        if enabled.status == 0 {
            if let token = parsePfToken(enabled.out + "\n" + enabled.err) {
                var tokens = readTokens()
                tokens.append(token)
                while tokens.count > maxTokens {
                    _ = try? tool(pfctl, ["-X", tokens.removeFirst()], allowFail: true)
                }
                try writeAtomic(Data((tokens.joined(separator: "\n") + "\n").utf8), to: tokenPath(), mode: 0o600)
            } else {
                note("pfctl -E printed no token; pf stays enabled after the block is lifted (harmless)")
            }
            return
        }
        // No -E on this pfctl: fall back to -e and accept "already enabled".
        let plain = try tool(pfctl, ["-e"], allowFail: true)
        let text = (plain.out + plain.err).lowercased()
        if plain.status != 0 && !text.contains("already enabled") {
            throw NetControlError.command(tool: "pfctl -E / pfctl -e", status: plain.status,
                                          text: "-E: \(trim(enabled.err)); -e: \(trim(plain.err))")
        }
    }

    private static func tokenPath() -> String { env.supportDir + "/pf-tokens" }

    static func readTokens() -> [String] {
        guard let text = try? String(contentsOfFile: tokenPath(), encoding: .utf8) else { return [] }
        return text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.allSatisfy { ("0"..."9").contains($0) } }
    }

    // MARK: - Family filter: pure text

    struct Service: Equatable { var name: String; var enabled: Bool }

    /// `networksetup -listallnetworkservices`: a header line, then one service per
    /// line; a leading "*" marks a disabled service.
    static func parseServices(_ output: String) -> [Service] {
        var services: [Service] = []
        for raw in output.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("An asterisk (*) denotes") || line.hasPrefix("**") { continue }
            if line.hasPrefix("*") {
                services.append(Service(name: String(line.dropFirst()), enabled: false))
            } else {
                services.append(Service(name: line, enabled: true))
            }
        }
        return services
    }

    /// `networksetup -getdnsservers`: addresses, or "There aren't any DNS Servers set on X."
    static func parseDNSServers(_ output: String) -> [String] {
        output.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { isIPAddress($0) }
    }

    /// SafeSearch: each hosts line pins the names to the address of Google's/Bing's
    /// restricted endpoint (hosts files cannot hold CNAMEs).
    struct SafeSearchRule { let via: String; let names: [String] }
    static let safeSearch: [SafeSearchRule] = [
        SafeSearchRule(via: "forcesafesearch.google.com", names: ["www.google.com", "google.com"]),
        SafeSearchRule(via: "strict.bing.com", names: ["www.bing.com"]),
        SafeSearchRule(via: "restrict.youtube.com",
                       names: ["www.youtube.com", "m.youtube.com", "youtubei.googleapis.com",
                               "youtube.googleapis.com", "www.youtube-nocookie.com"]),
    ]

    /// The marked block for /etc/hosts, or nil when nothing resolved.
    static func hostsBlock(_ resolved: [String: [String]]) -> String? {
        var lines: [String] = []
        for rule in safeSearch {
            for ip in resolved[rule.via] ?? [] {
                lines.append("\(ip) \(rule.names.joined(separator: " "))")
            }
        }
        guard !lines.isEmpty else { return nil }
        return ([hostsBegin] + lines + [hostsEnd]).joined(separator: "\n") + "\n"
    }

    /// Hosts text with every tinybell block removed. Everything outside the block
    /// stays byte for byte. A begin marker without an end marker is dropped only
    /// when nothing but tinybell lines follows it.
    static func hostsRemovingBlock(_ text: String) throws -> String {
        let lines = text.components(separatedBy: "\n")
        var kept: [String] = []
        var i = 0
        while i < lines.count {
            if lines[i].trimmingCharacters(in: .whitespaces) == hostsBegin {
                if let end = lines[(i + 1)...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == hostsEnd }) {
                    i = end + 1
                    continue
                }
                guard lines[i...].allSatisfy(isTinybellHostsLine) else {
                    throw NetControlError.io("hosts has a '\(hostsBegin)' line without an end marker and foreign lines after it; left untouched")
                }
                var result = kept.joined(separator: "\n")
                if !result.isEmpty && !result.hasSuffix("\n") { result += "\n" }
                return result
            }
            kept.append(lines[i])
            i += 1
        }
        return kept.joined(separator: "\n")
    }

    /// Remove the old block, then append the new one (nil = remove only).
    static func hostsApplying(_ text: String, block: String?) throws -> String {
        var base = try hostsRemovingBlock(text)
        guard let block = block else { return base }
        if !base.isEmpty && !base.hasSuffix("\n") { base += "\n" }
        return base + block
    }

    private static func isTinybellHostsLine(_ raw: String) -> Bool {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty || line == hostsBegin || line == hostsEnd { return true }
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard parts.count >= 2, isIPAddress(parts[0]) else { return false }
        let known = Set(safeSearch.flatMap { $0.names })
        return parts.dropFirst().allSatisfy { known.contains($0) }
    }

    /// Addresses of the previous block, by rule, so a failed lookup keeps the old pin.
    static func previousResolved(from hosts: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        var inside = false
        for raw in hosts.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == hostsBegin { inside = true; continue }
            if line == hostsEnd { inside = false; continue }
            guard inside else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2, isIPAddress(parts[0]),
                  let rule = safeSearch.first(where: { $0.names.contains(parts[1]) }) else { continue }
            result[rule.via, default: []].append(parts[0])
        }
        return result
    }

    /// `dscacheutil -q host -a name X` prints "ip_address: ..." / "ipv6_address: ..." lines.
    static func parseDscacheutilHost(_ output: String) -> [String] {
        var found: [String] = []
        for raw in output.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            for key in ["ip_address:", "ipv6_address:"] where line.hasPrefix(key) {
                found.append(line.dropFirst(key.count).trimmingCharacters(in: .whitespaces))
            }
        }
        return found
    }

    /// Only public unicast addresses may be pinned in /etc/hosts. A sinkhole answer
    /// (0.0.0.0, ::, a private or loopback address) would break the site instead.
    /// IPv4 first, at most four of each family, no duplicates.
    static func usableAddresses(_ ips: [String]) -> [String] {
        var v4: [String] = [], v6: [String] = []
        for ip in ips {
            if let b = ipBytes(ip, AF_INET), b.count == 4 {
                if isPublicIPv4(b) && !v4.contains(ip) { v4.append(ip) }
            } else if let b = ipBytes(ip, AF_INET6), b.count == 16 {
                if (b[0] & 0xE0) == 0x20 && !v6.contains(ip) { v6.append(ip) }   // 2000::/3 global unicast
            }
        }
        return Array(v4.prefix(4)) + Array(v6.prefix(4))
    }

    static func isPublicIPv4(_ b: [UInt8]) -> Bool {
        let (a, c) = (b[0], b[1])
        if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
        if a == 169 && c == 254 { return false }
        if a == 172 && (16...31).contains(c) { return false }
        if a == 192 && c == 168 { return false }
        if a == 100 && (64...127).contains(c) { return false }
        return true
    }

    static func ipBytes(_ text: String, _ family: Int32) -> [UInt8]? {
        if family == AF_INET {
            var addr = in_addr()
            guard inet_pton(AF_INET, text, &addr) == 1 else { return nil }
            return withUnsafeBytes(of: &addr) { Array($0) }
        }
        var addr = in6_addr()
        guard inet_pton(AF_INET6, text, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }

    static func isIPAddress(_ text: String) -> Bool {
        ipBytes(text, AF_INET) != nil || ipBytes(text, AF_INET6) != nil
    }

    // MARK: - Family filter: flows

    private static func familyOn() throws {
        try ensureDirectory(env.supportDir)
        let services = try listServices().filter { $0.enabled }
        guard !services.isEmpty else { throw NetControlError.io("no enabled network services") }
        var failures: [String] = []

        // 1. Save the original DNS, once per service, before touching anything.
        var backup = loadDNSBackup() ?? [:]
        var restorable: [Service] = []
        for service in services {
            if backup[service.name] != nil { restorable.append(service); continue }
            do {
                let current = try getDNS(service.name)
                backup[service.name] = current == filterServers ? [] : current
                restorable.append(service)
            } catch {
                failures.append("read DNS of \(service.name): \(error)")   // not changed: cannot be restored
            }
        }
        try saveDNSBackup(backup)

        // 2. Family DNS on every service we could save.
        for service in restorable {
            do { try setDNS(service.name, filterServers) } catch { failures.append("set DNS of \(service.name): \(error)") }
        }
        flushDNSCache()

        // 3. SafeSearch pins (needs resolution, so after the DNS switch).
        do { try applySafeSearch() } catch { failures.append("SafeSearch hosts: \(error)") }
        flushDNSCache()

        if !failures.isEmpty { throw NetControlError.failures(failures) }
    }

    private static func familyOff() throws {
        let services = try listServices()   // disabled ones too: they may have been enabled when we switched
        let backup = loadDNSBackup() ?? [:]
        var failures: [String] = []

        for service in services {
            do {
                if let original = backup[service.name] {
                    try setDNS(service.name, original)
                } else if let current = try? getDNS(service.name), current == filterServers {
                    try setDNS(service.name, [])   // ours, with no saved original: back to DHCP
                }   // (a service we cannot even read and never saved is not ours to fix)
            } catch {
                failures.append("restore DNS of \(service.name): \(error)")
            }
        }
        do { try removeSafeSearch() } catch { failures.append("SafeSearch hosts: \(error)") }
        flushDNSCache()

        // Keep the backup if anything failed, so a retry can still restore.
        if failures.isEmpty {
            try? FileManager.default.removeItem(atPath: dnsBackupPath())
        } else {
            throw NetControlError.failures(failures)
        }
    }

    private static func listServices() throws -> [Service] {
        parseServices(try tool(networksetup, ["-listallnetworkservices"]).out)
    }

    private static func getDNS(_ service: String) throws -> [String] {
        parseDNSServers(try netsetup(["-getdnsservers", service]).out)
    }

    private static func setDNS(_ service: String, _ servers: [String]) throws {
        try netsetup(["-setdnsservers", service] + (servers.isEmpty ? ["Empty"] : servers))
    }

    /// networksetup reports some failures as "** Error: ..." text, not an exit code.
    @discardableResult
    private static func netsetup(_ args: [String]) throws -> ToolResult {
        let result = try tool(networksetup, args)
        let text = result.out + result.err
        if text.contains("** Error") {
            throw NetControlError.command(tool: describe(networksetup, args), status: result.status, text: trim(text))
        }
        return result
    }

    private static func flushDNSCache() {
        for (path, args) in [(dscacheutil, ["-flushcache"]), (killall, ["-HUP", "mDNSResponder"])] {
            do { try tool(path, args) } catch { note("DNS cache flush: \(error)") }
        }
    }

    private static func applySafeSearch() throws {
        let current = try readUTF8(env.hosts)
        let previous = previousResolved(from: current)
        var resolved: [String: [String]] = [:]
        for rule in safeSearch {
            let fresh = usableAddresses(resolve(rule.via))
            resolved[rule.via] = fresh.isEmpty ? (previous[rule.via] ?? []) : fresh
        }
        let next = try hostsApplying(current, block: hostsBlock(resolved))
        if next != current { try writeAtomic(Data(next.utf8), to: env.hosts, mode: 0o644) }
        let unpinned = safeSearch.filter { (resolved[$0.via] ?? []).isEmpty }.map { $0.via }
        if !unpinned.isEmpty { note("SafeSearch not pinned (no address for \(unpinned.joined(separator: ", ")))") }
    }

    private static func removeSafeSearch() throws {
        let current = try readUTF8(env.hosts)
        let next = try hostsApplying(current, block: nil)
        if next != current { try writeAtomic(Data(next.utf8), to: env.hosts, mode: 0o644) }
    }

    private static func resolve(_ name: String) -> [String] {
        do {
            return parseDscacheutilHost(try tool(dscacheutil, ["-q", "host", "-a", "name", name], timeout: 8).out)
        } catch {
            note("cannot resolve \(name): \(error)")
            return []
        }
    }

    private static func dnsBackupPath() -> String { env.supportDir + "/dns-backup.json" }

    static func loadDNSBackup() -> [String: [String]]? {
        guard let data = FileManager.default.contents(atPath: dnsBackupPath()) else { return nil }
        do {
            return try JSONDecoder().decode([String: [String]].self, from: data)
        } catch {
            note("dns-backup.json is unreadable (\(error)); treated as missing")
            return nil
        }
    }

    static func saveDNSBackup(_ backup: [String: [String]]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try writeAtomic(try encoder.encode(backup), to: dnsBackupPath(), mode: 0o600)
        } catch let error as NetControlError {
            throw error
        } catch {
            throw NetControlError.io("cannot encode DNS backup: \(error)")
        }
    }

    // MARK: - Files and processes

    static func readUTF8(_ path: String) throws -> String {
        guard let data = FileManager.default.contents(atPath: path) else {
            throw NetControlError.io("cannot read \(path)")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw NetControlError.io("\(path) is not valid UTF-8; left untouched")
        }
        return text
    }

    /// Temp file in the same directory, then rename: a crash never leaves half a file.
    static func writeAtomic(_ data: Data, to path: String, mode: Int) throws {
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        } catch {
            throw NetControlError.io("cannot write \(path): \(error.localizedDescription)")
        }
    }

    private static func ensureDirectory(_ path: String) throws {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o755])
        } catch {
            throw NetControlError.io("cannot create \(path): \(error.localizedDescription)")
        }
    }

    private static func note(_ message: String) {
        FileHandle.standardError.write(Data("tinybelld: net: \(message)\n".utf8))
    }

    static func trim(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func describe(_ path: String, _ args: [String]) -> String {
        let name = (path as NSString).lastPathComponent
        return ([name] + args.map { $0.contains(" ") ? "\"\($0)\"" : $0 }).joined(separator: " ")
    }

    /// Run through `env.run`; a non-zero exit throws with the stderr text.
    @discardableResult
    static func tool(_ path: String, _ args: [String], timeout: TimeInterval = 30, allowFail: Bool = false) throws -> ToolResult {
        let result = try env.run(path, args, timeout)
        if result.status != 0 && !allowFail {
            let text = trim(result.err).isEmpty ? trim(result.out) : trim(result.err)
            throw NetControlError.command(tool: describe(path, args), status: result.status, text: text)
        }
        return result
    }

    private final class Capture: @unchecked Sendable { var data = Data() }

    /// The real runner: absolute path, no shell, stdout and stderr read in parallel,
    /// SIGTERM then SIGKILL when the timeout passes.
    static func execute(_ path: String, _ args: [String], _ timeout: TimeInterval) throws -> ToolResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch {
            throw NetControlError.io("cannot start \(path): \(error.localizedDescription)")
        }

        let outBuffer = Capture(), errBuffer = Capture()
        let readers = DispatchGroup()
        for (pipe, buffer) in [(outPipe, outBuffer), (errPipe, errBuffer)] {
            readers.enter()
            DispatchQueue.global().async {
                buffer.data = pipe.fileHandleForReading.readDataToEndOfFile()
                readers.leave()
            }
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            readers.wait()
            throw NetControlError.timeout(describe(path, args))
        }
        readers.wait()
        var status = process.terminationStatus
        if process.terminationReason == .uncaughtSignal { status += 128 }
        return ToolResult(status: status,
                          out: String(decoding: outBuffer.data, as: UTF8.self),
                          err: String(decoding: errBuffer.data, as: UTF8.self))
    }
}
