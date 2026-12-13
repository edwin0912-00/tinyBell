import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A lock source owned by a person or an expired timer. Schedule locks are
/// recorded separately so an expired schedule cannot clear either one.
public struct PolicyLock: Codable, Equatable {
    public var text: String
    public var actor: String
    public var changedAt: Double

    public init(text: String, actor: String, changedAt: Double) {
        self.text = text
        self.actor = actor
        self.changedAt = changedAt
    }
}

/// The small, durable portion of DeviceState that controls access to the Mac.
/// The phone token and unrelated telemetry remain outside this file.
public struct PersistedPolicy: Codable, Equatable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var revision: UInt64
    public var manualLock: PolicyLock?
    public var timerEnd: Double?
    public var timerText: String?
    public var timerLock: PolicyLock?
    public var schedule: [ScheduleItem]?
    public var scheduleHolders: [String]
    public var lastCommittedChange: Double

    public init(schemaVersion: Int = Self.currentSchemaVersion,
                revision: UInt64 = 0,
                manualLock: PolicyLock? = nil,
                timerEnd: Double? = nil,
                timerText: String? = nil,
                timerLock: PolicyLock? = nil,
                schedule: [ScheduleItem]? = nil,
                scheduleHolders: [String] = [],
                lastCommittedChange: Double = 0) {
        self.schemaVersion = schemaVersion
        self.revision = revision
        self.manualLock = manualLock
        self.timerEnd = timerEnd
        self.timerText = timerText
        self.timerLock = timerLock
        self.schedule = schedule
        self.scheduleHolders = scheduleHolders
        self.lastCommittedChange = lastCommittedChange
    }

    /// Restrict state that may be loaded from disk before it reaches a route.
    public func validationError() -> String? {
        guard schemaVersion == Self.currentSchemaVersion else { return "unsupported schema version" }
        guard revision < UInt64.max else { return "revision exhausted" }
        guard schedule?.count ?? 0 <= 64 else { return "too many schedule items" }
        guard scheduleHolders.count <= 64,
              Set(scheduleHolders).count == scheduleHolders.count,
              scheduleHolders.allSatisfy({ !$0.isEmpty && $0.count <= 120 }) else {
            return "invalid schedule ownership"
        }
        let lockIDs = Set((schedule ?? []).filter { $0.kind == "lock" }.map(\.id))
        guard Set(scheduleHolders).isSubset(of: lockIDs) else { return "schedule owner is missing its lock rule" }
        guard lastCommittedChange.isFinite, lastCommittedChange >= 0 else { return "invalid commit time" }
        if let timerEnd, !timerEnd.isFinite || timerEnd < 0 { return "invalid timer deadline" }
        if let timerText, timerText.count > 2_000 { return "timer text too long" }
        for owner in [manualLock, timerLock].compactMap({ $0 }) {
            guard owner.changedAt.isFinite, owner.changedAt >= 0,
                  owner.text.count <= 2_000, owner.actor.count <= 120 else {
                return "invalid lock owner"
            }
        }
        return nil
    }
}

public enum PolicyStoreLoad {
    case existing(PersistedPolicy)
    case recovered(PersistedPolicy)
    case fresh
    case recoveryRequired(String)
}

public enum PolicyStoreError: Error, CustomStringConvertible {
    case recoveryRequired
    case poisoned
    case invalid(String)
    case io(String)

    public var description: String {
        switch self {
        case .recoveryRequired: return "policy recovery is required"
        case .poisoned: return "policy storage is unavailable after an uncertain write"
        case .invalid(let reason): return "invalid policy: \(reason)"
        case .io(let reason): return "policy storage error: \(reason)"
        }
    }
}

/// Atomic, versioned storage with one validated prior copy. It serializes
/// callers and only advances its in-memory revision after the new file and
/// containing directory have both been synchronized.
public final class PolicyStore {
    private let directoryURL: URL
    private let primaryURL: URL
    private let backupURL: URL
    private let initializationURL: URL
    private let lock = NSLock()
    private var lastCommitted: PersistedPolicy?
    private var recoveryRequired = false
    private var poisoned = false

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
        self.primaryURL = directoryURL.appendingPathComponent("policy.json")
        self.backupURL = directoryURL.appendingPathComponent("policy.json.bak")
        self.initializationURL = directoryURL.appendingPathComponent("policy.initialized")
    }

    public func load() -> PolicyStoreLoad {
        lock.lock(); defer { lock.unlock() }

        let primary = read(primaryURL)
        switch primary {
        case .valid(let record, _):
            do {
                try ensureInitializationMarker()
            } catch {
                recoveryRequired = true
                return .recoveryRequired("cannot persist policy initialization marker: \(error)")
            }
            lastCommitted = record
            return .existing(record)
        case .missing, .invalid:
            break
        }

        let backup = read(backupURL)
        switch backup {
        case .valid(let record, _):
            do {
                try ensureInitializationMarker()
                // The backup is one revision behind the damaged primary. Its
                // unlocked state cannot prove the missing primary was also
                // unlocked, so require a parent review after every fallback.
                var recovered = record
                if recovered.manualLock == nil {
                    recovered.manualLock = PolicyLock(text: "Policy backup restored; parent review required",
                                                      actor: "policy-recovery",
                                                      changedAt: Date().timeIntervalSince1970)
                }
                guard recovered.revision < UInt64.max else { throw PolicyStoreError.invalid("revision exhausted") }
                recovered.revision += 1
                recovered.lastCommittedChange = Date().timeIntervalSince1970
                if let reason = recovered.validationError() { throw PolicyStoreError.invalid(reason) }
                try atomicWrite(try encode(recovered), to: primaryURL)
                lastCommitted = recovered
                return .recovered(recovered)
            } catch {
                recoveryRequired = true
                return .recoveryRequired("valid backup could not be restored: \(error)")
            }
        case .missing:
            if case .missing = primary {
                guard !FileManager.default.fileExists(atPath: initializationURL.path) else {
                    recoveryRequired = true
                    return .recoveryRequired("policy files are missing after policy initialization")
                }
                lastCommitted = nil
                return .fresh
            }
            recoveryRequired = true
            return .recoveryRequired("primary policy is corrupt and no backup exists")
        case .invalid(let reason):
            recoveryRequired = true
            return .recoveryRequired("primary and backup are invalid: \(reason)")
        }
    }

    /// Persist the next policy revision before publishing it to memory.
    /// A failed/uncertain write poisons this instance until the daemon restarts.
    @discardableResult
    public func save(_ proposed: PersistedPolicy, at date: Date = Date()) throws -> PersistedPolicy {
        lock.lock(); defer { lock.unlock() }
        guard !recoveryRequired else { throw PolicyStoreError.recoveryRequired }
        guard !poisoned else { throw PolicyStoreError.poisoned }

        var next = proposed
        next.schemaVersion = PersistedPolicy.currentSchemaVersion
        next.revision = (lastCommitted?.revision ?? 0) + 1
        next.lastCommittedChange = max(0, date.timeIntervalSince1970)
        if let reason = next.validationError() { throw PolicyStoreError.invalid(reason) }

        do {
            try ensureDirectory()
            // A durable marker comes first. If the daemon stops before the
            // primary commit completes, the next start fails closed instead
            // of treating an initialized state directory as a fresh install.
            try ensureInitializationMarker()
            if let committed = lastCommitted {
                // The backup always represents the policy that was live before
                // the next primary is atomically installed.
                try atomicWrite(try encode(committed), to: backupURL)
            }
            try atomicWrite(try encode(next), to: primaryURL)
            lastCommitted = next
            return next
        } catch {
            poisoned = true
            throw error
        }
    }

    /// Local administrator recovery after both policy copies fail validation.
    /// It preserves the unreadable files, then installs a locked policy as
    /// both the primary and its recovery copy. Remote unlock remains a
    /// separate explicit action after this procedure.
    @discardableResult
    public func recoverToLockedPolicy(text: String = "Policy recovered; parent review required",
                                      at date: Date = Date()) throws -> PersistedPolicy {
        lock.lock(); defer { lock.unlock() }
        guard recoveryRequired else { throw PolicyStoreError.invalid("local recovery is only for corrupt policy files") }
        do {
            try ensureDirectory()
            try ensureInitializationMarker()
            let stamp = "\(Int(date.timeIntervalSince1970))-\(UUID().uuidString)"
            for source in [primaryURL, backupURL] where FileManager.default.fileExists(atPath: source.path) {
                let bytes = try Data(contentsOf: source)
                let archive = directoryURL.appendingPathComponent("\(source.lastPathComponent).corrupt-\(stamp)")
                try atomicWrite(bytes, to: archive)
            }
            var recovered = PersistedPolicy(
                revision: 1,
                manualLock: PolicyLock(text: text, actor: "local-administrator",
                                       changedAt: max(0, date.timeIntervalSince1970)),
                lastCommittedChange: max(0, date.timeIntervalSince1970))
            recovered.schemaVersion = PersistedPolicy.currentSchemaVersion
            if let reason = recovered.validationError() { throw PolicyStoreError.invalid(reason) }
            let bytes = try encode(recovered)
            try atomicWrite(bytes, to: backupURL)
            try atomicWrite(bytes, to: primaryURL)
            lastCommitted = recovered
            recoveryRequired = false
            poisoned = false
            return recovered
        } catch {
            poisoned = true
            throw error
        }
    }

    private enum ReadResult {
        case valid(PersistedPolicy, Data)
        case missing
        case invalid(String)
    }

    private func read(_ url: URL) -> ReadResult {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .invalid("cannot read \(url.lastPathComponent)") }
        guard let policy = try? JSONDecoder().decode(PersistedPolicy.self, from: data) else {
            return .invalid("cannot decode \(url.lastPathComponent)")
        }
        if let reason = policy.validationError() { return .invalid("\(url.lastPathComponent): \(reason)") }
        return .valid(policy, data)
    }

    private func encode(_ policy: PersistedPolicy) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(policy)
    }

    private func ensureDirectory() throws {
        do {
            try FileManager.default.createDirectory(at: directoryURL,
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw PolicyStoreError.io("cannot create state directory: \(error)")
        }
    }

    private func ensureInitializationMarker() throws {
        guard !FileManager.default.fileExists(atPath: initializationURL.path) else { return }
        try atomicWrite(Data("tinyBell policy initialized v1\n".utf8), to: initializationURL)
    }

    /// Write and fsync a same-volume temporary, rename it over the target, then
    /// fsync the directory entry. Policy files are private to the daemon user.
    private func atomicWrite(_ data: Data, to destination: URL) throws {
        try ensureDirectory()
        let temporary = directoryURL.appendingPathComponent(".policy-\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard fd >= 0 else { throw ioError("create temporary policy") }
        var closeNeeded = true
        defer {
            if closeNeeded { _ = close(fd) }
            _ = unlink(temporary.path)
        }

        let writeResult = data.withUnsafeBytes { bytes -> Int32 in
            guard let base = bytes.baseAddress else { return 0 }
            var offset = 0
            while offset < bytes.count {
                let count = write(fd, base.advanced(by: offset), bytes.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if count == 0 { return -1 }
                offset += count
            }
            return 0
        }
        guard writeResult == 0, fsync(fd) == 0 else { throw ioError("write/sync temporary policy") }
        guard close(fd) == 0 else { closeNeeded = false; throw ioError("close temporary policy") }
        closeNeeded = false
        guard rename(temporary.path, destination.path) == 0 else { throw ioError("replace policy file") }

        let dirFD = open(directoryURL.path, O_RDONLY)
        guard dirFD >= 0 else { throw ioError("open policy directory") }
        defer { _ = close(dirFD) }
        guard fsync(dirFD) == 0 else { throw ioError("sync policy directory") }
    }

    private func ioError(_ operation: String) -> PolicyStoreError {
        let message = String(cString: strerror(errno))
        return .io("\(operation): \(message)")
    }
}
