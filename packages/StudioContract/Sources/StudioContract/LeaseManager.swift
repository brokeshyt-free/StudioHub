import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum LeaseError: Error, LocalizedError, Equatable, Sendable {
    case busy(GPULease)
    case lockFailed(Int32, String)
    case invalidMemoryCap(Double)
    case notOwned

    public var errorDescription: String? {
        switch self {
        case .busy(let lease):
            return "GPU lease is currently held by \(lease.owner.rawValue) (pid \(lease.pid)) for project '\(lease.projectID)'."
        case .lockFailed(let code, let message):
            return "Failed to lock GPU lease file (errno \(code)): \(message)"
        case .invalidMemoryCap(let cap):
            return "Memory cap \(cap) GB must be > 0 and <= 44 GB."
        case .notOwned:
            return "Cannot update or release GPU lease because it is not owned by this process."
        }
    }
}

public final class LeaseManager: Sendable {
    public let leaseURL: URL
    public let staleAfter: TimeInterval
    private let lockURL: URL

    public init(leaseURL: URL = StudioPaths().leaseFile, staleAfter: TimeInterval = 30.0) {
        self.leaseURL = leaseURL
        self.staleAfter = staleAfter
        self.lockURL = URL(fileURLWithPath: leaseURL.path + ".flock")
    }

    /// Acquires the exclusive GPU lease, recovering automatically if the previous holder is dead or stale.
    @discardableResult
    public func acquire(
        owner: WorkerOwner,
        projectID: String,
        memoryCapGB: Double = 28.0,
        stage: String? = nil,
        pid: Int32 = getpid(),
        now: Date = Date()
    ) throws -> GPULease {
        guard memoryCapGB > 0, memoryCapGB <= 44.0 else {
            throw LeaseError.invalidMemoryCap(memoryCapGB)
        }
        return try withFileLock {
            if let existing = readLeaseUnlocked() {
                let sameHolder = (existing.pid == pid && existing.owner == owner)
                if !sameHolder && isAlive(existing.pid) && !isStale(existing, now: now) {
                    throw LeaseError.busy(existing)
                }
            }
            let lease = GPULease(
                owner: owner,
                pid: pid,
                projectID: projectID,
                startedAt: now,
                heartbeatAt: now,
                memoryCapGB: memoryCapGB,
                stage: stage
            )
            try AtomicIO.writeJSON(lease, to: leaseURL)
            return lease
        }
    }

    /// Refreshes `heartbeat_at` (and optionally `stage`) if this process owns the lease.
    @discardableResult
    public func heartbeat(
        owner: WorkerOwner,
        stage: String? = nil,
        pid: Int32 = getpid(),
        now: Date = Date()
    ) throws -> GPULease {
        try withFileLock {
            guard var existing = readLeaseUnlocked(),
                  existing.pid == pid,
                  existing.owner == owner else {
                throw LeaseError.notOwned
            }
            existing.heartbeatAt = now
            if let stage { existing.stage = stage }
            try AtomicIO.writeJSON(existing, to: leaseURL)
            return existing
        }
    }

    /// Releases the lease only if owned by `owner` and `pid`.
    public func release(owner: WorkerOwner, pid: Int32 = getpid()) throws {
        try withFileLock {
            guard let existing = readLeaseUnlocked() else { return }
            guard existing.pid == pid && existing.owner == owner else {
                throw LeaseError.notOwned
            }
            try? FileManager.default.removeItem(at: leaseURL)
        }
    }

    /// Reads the current lease without taking ownership. Returns `nil` if absent.
    public func currentLease() throws -> GPULease? {
        try withFileLock {
            readLeaseUnlocked()
        }
    }

    /// Reads the current lease and returns `nil` if absent, stale, or owned by a dead PID.
    public func currentLiveLease(now: Date = Date()) throws -> GPULease? {
        try withFileLock {
            guard let existing = readLeaseUnlocked() else { return nil }
            return isStaleOrDead(existing, now: now) ? nil : existing
        }
    }

    /// Returns `true` if the lease's owning PID is no longer alive or its heartbeat is stale.
    public func isStaleOrDead(_ lease: GPULease, now: Date = Date()) -> Bool {
        !isAlive(lease.pid) || isStale(lease, now: now)
    }

    private func readLeaseUnlocked() -> GPULease? {
        guard FileManager.default.fileExists(atPath: leaseURL.path) else { return nil }
        return try? AtomicIO.readJSON(GPULease.self, from: leaseURL)
    }

    private func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno != ESRCH
    }

    private func isStale(_ lease: GPULease, now: Date) -> Bool {
        now.timeIntervalSince(lease.heartbeatAt) > staleAfter
    }

    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let dir = lockURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fd = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            let code = errno
            throw LeaseError.lockFailed(code, String(cString: strerror(code)))
        }
        defer { close(fd) }

        while flock(fd, LOCK_EX) != 0 {
            let code = errno
            if code == EINTR { continue }
            throw LeaseError.lockFailed(code, String(cString: strerror(code)))
        }
        defer { flock(fd, LOCK_UN) }

        return try body()
    }
}
