import Darwin
import Foundation

/// A small device-local ledger shared with the monitor extension. The flock is
/// on a separate, stable inode; atomic replacement of the JSON cannot bypass it.
/// Tokens never enter SwiftData, CloudKit, diagnostics, or exported documents.
final class ScreenTimeStore {
    static let appGroupID = "group.com.hinoshiba.pomogem"
    private let directory: URL?
    private let callbackWait: LockWait?

    init(directory: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)) {
        self.directory = directory?.appendingPathComponent("ScreenTime", isDirectory: true)
        callbackWait = nil
    }

    private init(directoryURL: URL?, wait: LockWait) {
        directory = directoryURL
        callbackWait = wait
    }

    /// One view per callback. Counting, registering and repairing must not
    /// each restart the wait when the app is suspended with a lock held.
    /// The app keeps its original, blocking store.
    func forCallback(lockTimeout: TimeInterval) -> ScreenTimeStore {
        ScreenTimeStore(directoryURL: directory, wait: LockWait(timeout: lockTimeout))
    }

    /// The ScreenTime folder itself. The focus shield keeps its own record
    /// there (`FocusShieldRecordStore`), so a store built on a temporary
    /// directory — every unit test — never reaches the real App Group.
    var directoryURL: URL? { directory }

    func snapshot() throws -> ScreenTimeState { try withState { state, _ in (state, .none) } }

    @discardableResult
    func update<T>(_ operation: (inout ScreenTimeState) throws -> T) throws -> T {
        try withState { state, _ in (try operation(&state), .required) }
    }

    func pendingLearningReceipts(limit: Int = 64) throws -> [ScreenTimeReceipt] {
        try snapshot().pendingLearningReceipts(limit: limit)
    }

    func acknowledgeLearningReceipts(ids: [UUID]) throws {
        try update { $0.acknowledge(Set(ids)) }
    }

    /// Returns whether the ledger actually advanced, so the extension can log
    /// an awarded callback apart from one its fences discarded.
    @discardableResult
    func record(runID: UUID, threshold: Int, now: Date = Date()) throws -> Bool {
        try withState { state, _ in
            let outcome = state.record(runID: runID, threshold: threshold, now: now)
            return (outcome == .recorded, outcome == .recorded ? .required : .none)
        }
    }

    /// The extension checks ownership, records progress and counts the callback
    /// in one locked read. A rebind between these steps could otherwise charge
    /// diagnostics to the next ledger epoch. A late event must never create one.
    func recordThreshold(
        runID: UUID, registrationID: UUID?, threshold: Int, statusUnknown: Bool, now: Date
    ) throws -> ScreenTimeCallbackCounters.ThresholdOutcome {
        try withState { state, exists in
            let outcome = state.record(
                runID: runID, registrationID: registrationID, threshold: threshold, now: now
            )
            guard exists else { return (outcome, .none) }
            state.countThresholdCallback(outcome, statusUnknown: statusUnknown, now: now)
            return (outcome, outcome == .recorded ? .required : .diagnostic)
        }
    }

    /// Diagnostics only: bumps counters in a ledger that already exists.
    ///
    /// Never creates one. A DeviceActivity callback can reach the extension
    /// before the app has ever bound a ledger, and a file written there would
    /// be an owner-less state with a fresh epoch that no user action asked for.
    /// Never throws either: a callback's real work must not be lost to a
    /// failed count, and a ledger that cannot be written cannot record its own
    /// unavailability anyway.
    func countCallback(_ operation: (inout ScreenTimeState) -> Void) {
        guard ledgerExists else { return }
        try? withState { state, exists in
            guard exists else { return ((), .none) }
            operation(&state)
            return ((), .diagnostic)
        }
    }

    /// Whether a ledger is already on disk. Both readers that must not CREATE
    /// one ask this first: the extension's callback counting, and the app's
    /// read-only diagnostics mirror.
    var ledgerExists: Bool {
        guard let directory else { return false }
        return ScreenTimeFiles.exists(directory.appendingPathComponent("ledger.json"))
    }

    /// Complete app erasure also owns this App Group. Keep both stable locks
    /// while stopping callbacks and replacing even an unreadable ledger.
    func eraseAllData(stoppingMonitoring: () -> Void) throws {
        guard directory != nil else {
            stoppingMonitoring()
            return
        }
        try withMonitoringLock {
            stoppingMonitoring()
            try withState(discardingExisting: true) { _, _ in ((), .required) }
        }
    }

    /// Serialize registration across the app and extension separately from the
    /// receipt lock. Framework calls can trigger callbacks that write receipts.
    /// `timeout` bounds the wait and throws `unavailable` instead: the app can
    /// be suspended while it holds this lock, and a monitor extension that
    /// blocks in flock waiting for it is killed for running too long.
    func withMonitoringLock<T>(timeout: TimeInterval? = nil, _ operation: () throws -> T) throws -> T {
        guard let directory else { throw ScreenTimeError.unavailable }
        try ScreenTimeFiles.prepare(directory)
        let descriptor = try ScreenTimeFiles.openLock(directory.appendingPathComponent("monitoring.lock"))
        defer { close(descriptor) }
        var limit = timeout
        if let remaining = callbackWait?.remaining {
            limit = min(remaining, timeout ?? remaining)
        }
        try Self.lockExclusively(descriptor, timeout: limit)
        defer { flock(descriptor, LOCK_UN) }
        return try operation()
    }

    private struct LockWait {
        let started = ContinuousClock.now
        let timeout: TimeInterval

        var remaining: TimeInterval {
            guard timeout.isFinite else { return 0 }
            let elapsed = started.duration(to: .now).components
            return max(0, timeout - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18)
        }
    }

    /// Shared with `FocusShieldRecordStore`, whose lock follows the same rule.
    static func lockExclusively(_ descriptor: Int32, timeout: TimeInterval?) throws {
        guard let timeout else {
            while flock(descriptor, LOCK_EX) != 0 {
                guard errno == EINTR else { throw ScreenTimeError.unavailable }
            }
            return
        }
        // Always allow one immediate attempt. Short receipt writes normally
        // finish within milliseconds. Back off on longer registration waits.
        let wait = LockWait(timeout: timeout)
        var delay: TimeInterval = 0.001
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw ScreenTimeError.unavailable }
            let remaining = wait.remaining
            guard remaining > 0 else { throw ScreenTimeError.unavailable }
            Thread.sleep(forTimeInterval: min(delay, remaining))
            guard wait.remaining > 0 else { throw ScreenTimeError.unavailable }
            delay = min(delay * 2, 0.05)
        }
    }

    private enum Write { case none, diagnostic, required }

    private func withState<T>(
        discardingExisting: Bool = false,
        _ operation: (inout ScreenTimeState, Bool) throws -> (result: T, write: Write)
    ) throws -> T {
        guard let directory else { throw ScreenTimeError.unavailable }
        try ScreenTimeFiles.prepare(directory)
        let descriptor = try ScreenTimeFiles.openLock(directory.appendingPathComponent("ledger.lock"))
        defer { close(descriptor) }
        try Self.lockExclusively(descriptor, timeout: callbackWait?.remaining)
        defer { flock(descriptor, LOCK_UN) }
        let url = directory.appendingPathComponent("ledger.json")
        var state: ScreenTimeState
        let data = discardingExisting ? nil : try ScreenTimeFiles.read(url)
        if let data {
            do {
                state = try JSONDecoder().decode(ScreenTimeState.self, from: data)
                guard state.isValid else { throw ScreenTimeError.corruptedState }
            } catch { throw ScreenTimeError.corruptedState }
        } else {
            state = ScreenTimeState()
        }
        let (result, write) = try operation(&state, data != nil)
        if write != .none {
            do {
                guard state.isValid else { throw ScreenTimeError.corruptedState }
                try ScreenTimeFiles.write(JSONEncoder().encode(state), to: url)
            } catch {
                // Never turn a diagnostic-only write into an award or a retry.
                if write == .required { throw error }
            }
        }
        return result
    }
}

/// Only the app and monitor share this local folder. Treat a missing record
/// separately from a failed read. Never wait for a special file, follow a
/// redirected lock, or recursively delete an unexpected directory.
enum ScreenTimeFiles {
    private static func metadata(_ url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw ScreenTimeError.unavailable
    }

    private static func hasDirectory(_ url: URL) throws -> Bool {
        guard let info = try metadata(url) else { return false }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw ScreenTimeError.unavailable }
        return true
    }

    static func prepare(_ directory: URL) throws {
        if try !hasDirectory(directory) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard try hasDirectory(directory) else { throw ScreenTimeError.unavailable }
        }
        var local = directory
        local.removeAllCachedResourceValues()
        if try local.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try local.setResourceValues(values)
        }
    }

    static func exists(_ url: URL) -> Bool {
        // Advisory only. A read or write always checks the file for itself.
        guard (try? hasDirectory(url.deletingLastPathComponent())) == true else { return false }
        return (try? metadata(url)) != nil
    }

    static func openLock(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw ScreenTimeError.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            close(fd)
            throw ScreenTimeError.unavailable
        }
        return fd
    }

    static func read(_ url: URL) throws -> Data? {
        guard try hasDirectory(url.deletingLastPathComponent()) else { return nil }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw ScreenTimeError.corruptedState
        }
        defer { close(fd) }
        // An unlocked reader may already hold the old inode across an atomic
        // replacement. It still has a complete snapshot with zero links.
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink <= 1 else {
            throw ScreenTimeError.corruptedState
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try handle.readToEnd() ?? Data()
    }

    static func write(_ data: Data, to url: URL) throws {
        guard try hasDirectory(url.deletingLastPathComponent()) else { throw ScreenTimeError.unavailable }
        if let info = try metadata(url) {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw ScreenTimeError.unavailable
            }
        }
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func remove(_ url: URL) throws {
        guard try hasDirectory(url.deletingLastPathComponent()) else { return }
        guard unlink(url.path) == 0 || errno == ENOENT else { throw ScreenTimeError.unavailable }
    }
}
