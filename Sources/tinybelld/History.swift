import Foundation
import SQLite3

// Disclosed browser-history export (docs/features-v2.md, "Scope update"). Like
// Apple Screen Time and Google Family Link: the agent is visible, the child
// knows it is installed, and the owner approved this on 2026-10-30. The daemon
// serves the result to the parent's phone as JSON (GET /history, token).
//
// Reads, as root, the history databases of the child's browsers:
//   Chromium family  <home>/Library/Application Support/<vendor>/<profile>/History
//                    (Chrome, Brave, Edge, Arc, Chromium, Vivaldi, Opera)
//   Safari           <home>/Library/Safari/History.db   (needs Full Disk Access)
//   Firefox          <home>/Library/Application Support/Firefox/Profiles/*/places.sqlite
// A running browser holds its database locked, so each file (plus its -wal) is
// copied to a private temp dir first and the copy is queried. Nothing is written
// back, and the copies are deleted before the call returns.

struct HistoryEntry: Codable, Equatable {
    var url: String
    var title: String
    var visitedAt: Double   // unix seconds
    var browser: String
}

enum BrowserHistory {
    static let maxEntries = 2000

    /// Entries of the last `days` days from every browser of `user`, newest first,
    /// at most 2000, without browser-internal pages (chrome://, about:, ...).
    static func export(user: String, days: Int) -> [HistoryEntry] {
        guard isSafeUserName(user) else { return [] }
        return export(home: "/Users/" + user, days: days, now: Date(), limit: BrowserHistory.maxEntries)
    }

    /// Same, for an explicit home directory and clock (the scratch harness uses this).
    static func export(home: String, days: Int, now: Date, limit: Int = BrowserHistory.maxEntries) -> [HistoryEntry] {
        guard days > 0, limit > 0 else { return [] }
        let since = now.timeIntervalSince1970 - Double(min(days, 3650)) * 86_400
        sweepStaleWorkDirs()
        guard let work = makeWorkDir() else {
            noteOnce("workdir", "cannot create a temp directory for history copies")
            return []
        }
        defer { try? FileManager.default.removeItem(atPath: work) }

        var all: [HistoryEntry] = []
        for source in sources(home: home) {
            all += readSource(source, since: since, limit: limit, work: work)
        }
        all.sort { a, b in
            if a.visitedAt != b.visitedAt { return a.visitedAt > b.visitedAt }
            if a.browser != b.browser { return a.browser < b.browser }
            return a.url < b.url
        }
        if all.count > limit { all.removeSubrange(limit...) }
        return all
    }

    /// A short account name only: no path pieces that could leave /Users.
    static func isSafeUserName(_ user: String) -> Bool {
        !user.isEmpty && user.count <= 64 && user != "." && user != ".."
            && !user.contains("/") && !user.contains("\0")
    }

    // MARK: - Sources

    private enum Engine { case chromium, safari, firefox }
    private struct Source { let browser: String; let engine: Engine; let path: String }

    /// Application Support sub-folder of each Chromium-based browser. Opera keeps
    /// its History directly in the folder, the others one level down per profile.
    private static let chromiumRoots: [(browser: String, folder: String)] = [
        ("Chrome", "Google/Chrome"),
        ("Brave", "BraveSoftware/Brave-Browser"),
        ("Edge", "Microsoft Edge"),
        ("Arc", "Arc/User Data"),
        ("Chromium", "Chromium"),
        ("Vivaldi", "Vivaldi"),
        ("Opera", "com.operasoftware.Opera"),
    ]

    private static func sources(home: String) -> [Source] {
        let fm = FileManager.default
        let support = home + "/Library/Application Support"
        var found: [Source] = []

        for (browser, folder) in chromiumRoots {
            let root = support + "/" + folder
            var candidates = [root + "/History"]
            for name in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted() {
                candidates.append(root + "/" + name + "/History")
            }
            for path in candidates where fm.fileExists(atPath: path) {
                found.append(Source(browser: browser, engine: .chromium, path: path))
            }
        }

        let profiles = support + "/Firefox/Profiles"
        for name in ((try? fm.contentsOfDirectory(atPath: profiles)) ?? []).sorted() {
            let path = profiles + "/" + name + "/places.sqlite"
            if fm.fileExists(atPath: path) { found.append(Source(browser: "Firefox", engine: .firefox, path: path)) }
        }

        // Always a candidate, never pre-checked with stat: a Full Disk Access denial
        // must show up as a permission error, not look like "Safari is not installed".
        found.append(Source(browser: "Safari", engine: .safari, path: home + "/Library/Safari/History.db"))
        return found
    }

    // MARK: - Reading one database

    private static func readSource(_ source: Source, since: Double, limit: Int, work: String) -> [HistoryEntry] {
        let probe = open(source.path, O_RDONLY | O_NONBLOCK)
        if probe < 0 {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return [] }   // browser not installed or never used
            if source.engine == .safari && (code == EPERM || code == EACCES) {
                noteSafariDenied()
            } else {
                noteOnce(source.path, "cannot open \(source.path): \(String(cString: strerror(code)))")
            }
            return []
        }
        close(probe)

        let copy = work + "/" + UUID().uuidString + ".sqlite"
        defer { removeCopy(copy) }
        for _ in 1...3 {
            removeCopy(copy)
            let code = snapshot(source.path, to: copy)
            if code != 0 {
                noteOnce(source.path, "cannot copy \(source.path): \(String(cString: strerror(code)))")
                return []
            }
            if let rows = query(copy, source: source, since: since, limit: limit) { return rows }
            // The browser may have written while the copy was made; take a fresh one.
        }
        noteOnce(source.path, "cannot read \(source.path): damaged or unsupported schema")
        return []
    }

    /// Visible, user-meaningful visits only, newest first.
    ///   Chromium: the end of a redirect chain, not a subframe (what the History page shows).
    ///   Safari:   not the source hop of a redirect.
    ///   Firefox:  not hidden and not an embedded-frame visit.
    /// The second variant of each is the plain fallback for an unexpected schema.
    private static func sqlVariants(_ engine: Engine) -> [String] {
        let order = " ORDER BY v.visit_time DESC LIMIT ?2"
        switch engine {
        case .chromium:
            let base = "SELECT u.url, u.title, v.visit_time FROM visits v JOIN urls u ON u.id = v.url "
                + "WHERE v.visit_time >= ?1 AND " + notInternal("u.url")
            // 536870912 = CHAIN_END (0x20000000); core types 3 and 4 are subframes.
            let visible = " AND (v.transition & 536870912) != 0 AND (v.transition & 255) NOT IN (3, 4)"
            return [base + visible + order, base + order]
        case .safari:
            let base = "SELECT i.url, v.title, v.visit_time FROM history_visits v "
                + "JOIN history_items i ON i.id = v.history_item "
                + "WHERE v.visit_time >= ?1 AND " + notInternal("i.url")
            return [base + " AND v.redirect_destination IS NULL" + order, base + order]
        case .firefox:
            let base = "SELECT p.url, p.title, v.visit_date FROM moz_historyvisits v "
                + "JOIN moz_places p ON p.id = v.place_id "
                + "WHERE v.visit_date >= ?1 AND " + notInternal("p.url")
            let firefoxOrder = " ORDER BY v.visit_date DESC LIMIT ?2"
            return [base + " AND p.hidden = 0 AND v.visit_type != 4" + firefoxOrder, base + firefoxOrder]
        }
    }

    /// Browser-internal pages are not browsing. Also applied in Swift (isInternal).
    private static let internalPrefixes = [
        "about:", "chrome://", "chrome-extension://", "chrome-search://", "chrome-untrusted://",
        "chrome-error://", "devtools://", "edge://", "brave://", "arc://", "vivaldi://", "opera://",
        "view-source:", "moz-extension://", "place:", "topsites://", "favorites://", "bookmarks://",
    ]

    private static func notInternal(_ column: String) -> String {
        internalPrefixes.map { "\(column) NOT LIKE '\($0)%'" }.joined(separator: " AND ")
    }

    static func isInternal(_ url: String) -> Bool {
        let lower = url.lowercased()
        return internalPrefixes.contains { lower.hasPrefix($0) }
    }

    // Chrome counts microseconds from 1601-01-01, Safari seconds from 2001-01-01,
    // Firefox microseconds from 1970-01-01.
    static let chromeEpochOffset = 11_644_473_600.0
    static let cocoaEpochOffset = 978_307_200.0

    private static func query(_ dbPath: String, source: Source, since: Double, limit: Int) -> [HistoryEntry]? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }   // the copy is ours: opening it read-write lets SQLite replay the -wal
        sqlite3_busy_timeout(db, 3000)
        for sql in sqlVariants(source.engine) {
            if let rows = run(sql, on: db, source: source, since: since, limit: limit) { return rows }
        }
        return nil
    }

    private static func run(_ sql: String, on db: OpaquePointer?, source: Source, since: Double, limit: Int) -> [HistoryEntry]? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            return nil
        }
        defer { sqlite3_finalize(statement) }

        switch source.engine {
        case .chromium: sqlite3_bind_int64(statement, 1, Int64((since + chromeEpochOffset) * 1_000_000))
        case .firefox:  sqlite3_bind_int64(statement, 1, Int64(since * 1_000_000))
        case .safari:   sqlite3_bind_double(statement, 1, since - cocoaEpochOffset)
        }
        sqlite3_bind_int64(statement, 2, Int64(limit))

        var rows: [HistoryEntry] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { return nil }
            guard let urlText = sqlite3_column_text(statement, 0) else { continue }
            let url = String(cString: urlText)
            if url.isEmpty || isInternal(url) { continue }
            let title = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? ""
            let unix: Double
            switch source.engine {
            case .chromium: unix = Double(sqlite3_column_int64(statement, 2)) / 1_000_000 - chromeEpochOffset
            case .firefox:  unix = Double(sqlite3_column_int64(statement, 2)) / 1_000_000
            case .safari:   unix = sqlite3_column_double(statement, 2) + cocoaEpochOffset
            }
            rows.append(HistoryEntry(url: url, title: title, visitedAt: unix, browser: source.browser))
        }
        return rows
    }

    // MARK: - Copying

    private struct Stamp: Equatable { var size: Int64; var sec: Int; var nsec: Int }

    private static func stamp(_ path: String) -> Stamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Stamp(size: Int64(info.st_size), sec: Int(info.st_mtimespec.tv_sec), nsec: Int(info.st_mtimespec.tv_nsec))
    }

    /// Copies the database and its -wal. The pair is only consistent if the main
    /// file did not change during the copy (that happens when the browser
    /// checkpoints), so the copy is repeated up to three times until it holds.
    /// Returns 0 or the errno of the first failure.
    private static func snapshot(_ source: String, to destination: String) -> Int32 {
        for _ in 1...3 {
            let before = stamp(source)
            let main = copyFile(source, to: destination)
            if main != 0 { return main }
            let wal = copyFile(source + "-wal", to: destination + "-wal")
            if wal != 0 && wal != ENOENT { return wal }
            if wal == ENOENT { unlink(destination + "-wal") }
            if stamp(source) == before { return 0 }
        }
        return 0   // the browser is busy; the last copy is the best available
    }

    /// A history database is a regular file well under this size. Anything else (a
    /// FIFO or device the user planted, a runaway file) is skipped: this runs as
    /// root, must not hang, and must not fill the system volume with copies.
    private static let maxDatabaseBytes: Int64 = 2 << 30

    private static func copyFile(_ source: String, to destination: String) -> Int32 {
        let input = open(source, O_RDONLY | O_NONBLOCK)   // O_NONBLOCK: opening a FIFO must not wait for a writer
        if input < 0 { return errno }
        defer { close(input) }
        var info = stat()
        if fstat(input, &info) != 0 { return errno }
        if (info.st_mode & S_IFMT) != S_IFREG { return EFTYPE }
        if Int64(info.st_size) > maxDatabaseBytes { return EFBIG }
        let output = open(destination, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if output < 0 { return errno }
        defer { close(output) }

        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if count == 0 { return 0 }
            var done = 0
            while done < count {
                let written = buffer.withUnsafeBytes { write(output, $0.baseAddress! + done, count - done) }
                if written < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                done += written
            }
        }
    }

    private static func removeCopy(_ path: String) {
        for suffix in ["", "-wal", "-shm", "-journal"] { unlink(path + suffix) }
    }

    /// A crash in the middle of an export would leave copies of the child's history
    /// behind. They are deleted on the next export once they are an hour old (a
    /// younger one may belong to an export that is still running).
    private static func sweepStaleWorkDirs() {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.path
        for name in (try? fm.contentsOfDirectory(atPath: base)) ?? [] where name.hasPrefix(workDirPrefix) {
            let path = base + "/" + name
            let modified = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            if let modified = modified, Date().timeIntervalSince(modified) > 3600 { try? fm.removeItem(atPath: path) }
        }
    }

    private static let workDirPrefix = "tinybell-history-"

    private static func makeWorkDir() -> String? {
        let fm = FileManager.default
        for base in [fm.temporaryDirectory.path, "/private/tmp"] {
            let dir = base + "/" + workDirPrefix + UUID().uuidString
            if (try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])) != nil {
                return dir
            }
        }
        return nil
    }

    // MARK: - Logging (each problem once, so a phone that refreshes does not flood the log)

    private static let noteLock = NSLock()
    private static var noted = Set<String>()

    private static func noteOnce(_ key: String, _ message: String) {
        noteLock.lock(); defer { noteLock.unlock() }
        guard noted.insert(key).inserted else { return }
        FileHandle.standardError.write(Data("tinybelld: history: \(message)\n".utf8))
    }

    private static func noteSafariDenied() {
        noteLock.lock(); defer { noteLock.unlock() }
        guard noted.insert("safari-fda").inserted else { return }
        FileHandle.standardError.write(Data("tinybelld: Safari history needs Full Disk Access for tinybelld\n".utf8))
    }
}
