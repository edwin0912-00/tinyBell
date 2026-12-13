import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Serialized, atomic routine ledger. A rejected/failed write never publishes
/// the next state to the UI, and existing corrupt data is not overwritten.
public final class RoutineStore {
    private let file: URL
    private let lock = NSLock()
    private var book: RoutineBook
    public init(file: URL, initialPlan: RoutinePlan = .starter) throws {
        self.file = file
        if FileManager.default.fileExists(atPath: file.path) {
            book = try JSONDecoder().decode(RoutineBook.self, from: Data(contentsOf: file))
            if let problem = book.validationError() { throw RoutineError.invalidPlan(problem) }
        } else {
            if let problem = initialPlan.validationError() { throw RoutineError.invalidPlan(problem) }
            book = RoutineBook(plan: initialPlan)
            try persist(book)
        }
    }
    private func persist(_ next: RoutineBook) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(next)
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".routine-\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw RoutineError.unavailable }
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        var closed = false
        defer { if !closed { handle.closeFile() } }
        let written = data.withUnsafeBytes { bytes -> Bool in
            guard let base = bytes.baseAddress else { return bytes.isEmpty }
            var offset = 0
            while offset < bytes.count {
                let n = write(handle.fileDescriptor, base.advanced(by: offset), bytes.count-offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                offset += n
            }
            return true
        }
        guard written, fsync(handle.fileDescriptor) == 0 else { throw RoutineError.unavailable }
        handle.closeFile(); closed = true
        guard rename(temporary.path, file.path) == 0 else { throw RoutineError.unavailable }
        let dir = open(file.deletingLastPathComponent().path, O_RDONLY)
        if dir >= 0 { _ = fsync(dir); _ = close(dir) }
    }
    private func change(_ transform: (inout RoutineBook) throws -> Void) throws {
        lock.lock(); defer { lock.unlock() }
        var next = book
        try transform(&next)
        guard next != book else { return }
        if let reason = next.validationError() { throw RoutineError.invalidPlan(reason) }
        try persist(next)
        book = next
    }
    public func snapshot(at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> RoutineSnapshot {
        lock.lock(); defer { lock.unlock() }
        return book.snapshot(at: date, calendar: calendar)
    }
    public func start(key: String, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws {
        try change { try $0.start(key: key, at: date, calendar: calendar) }
    }
    public func finish(key: String, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws {
        try change { try $0.finish(key: key, at: date, calendar: calendar) }
    }
    public func configure(_ plan: RoutinePlan, expectedRevision: Int, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws {
        try change { try $0.configure(plan, expectedRevision: expectedRevision, at: date, calendar: calendar) }
    }
    public func releaseToday(_ release: Bool, at date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) throws {
        try change { $0.releaseToday(release, at: date, calendar: calendar) }
    }
}
