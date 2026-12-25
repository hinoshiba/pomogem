import Foundation
import SwiftData

/// Versioned external export. Screen Time records stay in personal storage.
///
/// Encode one record at a time and coalesce short writes in a bounded buffer.
/// A long-lived account can contain hundreds of thousands of sessions, so the
/// export never constructs the entire Codable object graph in memory.
enum PomoGemDataExportPolicy {
    static let format = "jp.hinoshiba.pomogem.user-data"
    static let schemaVersion = 4
    static let batchSize = 256
    static let staleFileAge: TimeInterval = 24 * 60 * 60

    static let directoryPrefix = "pomogem-data-export-"
    fileprivate static let partialFilename = "pomogem-data.partial"

    static var privacyDisclosure: String {
        String(localized: "スクリーンタイムの記録と、記録元を確認できない結晶・地層は書き出しません。", table: "Settings",
               comment: "External JSON export excludes Screen Time and unverifiable summaries; personal records and private iCloud stay intact")
    }

    fileprivate static func encodeSessionIDs(_ ids: [UUID]) -> String {
        let data = try? JSONEncoder().encode(ids.map(\.uuidString))
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
}

struct PomoGemDataExportAppInfo: Codable, Equatable, Sendable {
    let version: String
    let build: String
}

struct PomoGemDataExportRecordCounts: Codable, Equatable, Sendable {
    let subjects: Int
    let studySessions: Int
    let achievementStones: Int
    let aggregatePebbles: Int
    let legacyStrata: Int
    let legacyBedrocks: Int
    let gachaStates: Int
    let preferences: Int
    let activityResetMarkers: Int
    let syncedFocusTimers: Int
    let focusTimerDeviceClaims: Int
    let rareRewardPendingCommits: Int
    let rareRewardLedgerCursors: Int

    var total: Int {
        subjects
            + studySessions
            + achievementStones
            + aggregatePebbles
            + legacyStrata
            + legacyBedrocks
            + gachaStates
            + preferences
            + activityResetMarkers
            + syncedFocusTimers
            + focusTimerDeviceClaims
            + rareRewardPendingCommits
            + rareRewardLedgerCursors
    }
}

struct PomoGemDataExportProgress: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case preparing
        case writing(collectionName: String)
        case finishing
    }

    let phase: Phase
    let completedRecords: Int
    let estimatedTotalRecords: Int

    var fractionCompleted: Double {
        if phase == .finishing { return 1 }
        guard estimatedTotalRecords > 0 else {
            return phase == .finishing ? 1 : 0
        }
        return min(1, Double(completedRecords) / Double(estimatedTotalRecords))
    }

    var accessibilityDescription: String {
        switch phase {
        case .preparing:
            return String(localized: "データを書き出す準備中", table: "Settings", comment: "Export progress: preparing")
        case let .writing(collectionName):
            guard estimatedTotalRecords > 0 else {
                return String(
                    localized: "\(collectionName)を書き出し中",
                    table: "Settings",
                    comment: "Export progress; the argument is the kind of record being written, e.g. focus sessions"
                )
            }
            return String(
                localized: "\(collectionName)を書き出し中、\(estimatedTotalRecords)件中\(completedRecords)件",
                table: "Settings",
                comment: "Export progress. The first argument is the kind of record being written, the second the estimated total, the third how many are done"
            )
        case .finishing:
            return String(localized: "データの書き出しを仕上げています", table: "Settings", comment: "Export progress: finishing the file")
        }
    }
}

struct PomoGemDataExportResult: Equatable, Sendable {
    let fileURL: URL
    let recordCounts: PomoGemDataExportRecordCounts
    let exportedAt: Date
}

enum PomoGemDataExporter {
    /// Removes an export created in this process-owned temporary namespace.
    /// Arbitrary URLs are deliberately ignored so a malformed share callback
    /// can never turn cleanup into a broad delete operation.
    static func removeExport(at fileURL: URL) throws {
        guard let directory = ownedTemporaryDirectory(containing: fileURL) else {
            return
        }
        let manager = FileManager.default
        if manager.fileExists(atPath: directory.path) {
            try manager.removeItem(at: directory)
        }
    }

    /// Cleans up a share sheet that was abandoned by an OS interruption.
    /// Normal exports are deleted as soon as the system share sheet closes.
    @discardableResult
    static func removeStaleTemporaryExports(
        now: Date = .now,
        olderThan age: TimeInterval = PomoGemDataExportPolicy.staleFileAge
    ) throws -> Int {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.standardizedFileURL
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isSymbolicLinkKey,
            .creationDateKey,
            .contentModificationDateKey
        ]
        let children = try manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )
        var removed = 0
        for child in children where isOwnedDirectoryName(child.lastPathComponent) {
            let values = try child.resourceValues(forKeys: keys)
            guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
            let timestamp = values.contentModificationDate ?? values.creationDate ?? .distantFuture
            guard now.timeIntervalSince(timestamp) >= max(0, age) else { continue }
            try manager.removeItem(at: child)
            removed += 1
        }
        return removed
    }

    private static func ownedTemporaryDirectory(containing fileURL: URL) -> URL? {
        let root = FileManager.default.temporaryDirectory.standardizedFileURL
        let file = fileURL.standardizedFileURL
        let directory = file.deletingLastPathComponent()
        guard directory.deletingLastPathComponent() == root,
              isOwnedDirectoryName(directory.lastPathComponent)
        else { return nil }
        return directory
    }

    private static func isOwnedDirectoryName(_ name: String) -> Bool {
        guard name.hasPrefix(PomoGemDataExportPolicy.directoryPrefix) else { return false }
        let suffix = String(name.dropFirst(PomoGemDataExportPolicy.directoryPrefix.count))
        return UUID(uuidString: suffix) != nil
    }
}

@ModelActor
actor PomoGemDataExportWorker {
    typealias ProgressHandler = @Sendable (PomoGemDataExportProgress) -> Void

    func export(
        appInfo: PomoGemDataExportAppInfo,
        exportedAt: Date = .now,
        destinationRoot: URL? = nil,
        includesRetainedRareRewardModels: Bool = RareRewardReleasePolicy.isEnabled,
        progress: @escaping ProgressHandler = { _ in }
    ) throws -> PomoGemDataExportResult {
        try Task.checkCancellation()
        let shouldIncludeRetainedRareRewardModels = RareRewardReleasePolicy
            .permitsInternalTestOverride(includesRetainedRareRewardModels)
        progress(PomoGemDataExportProgress(
            phase: .preparing,
            completedRecords: 0,
            estimatedTotalRecords: 0
        ))

        let estimatedCounts = try fetchRecordCounts(
            includesRetainedRareRewardModels: shouldIncludeRetainedRareRewardModels
        )
        let privateSessionIDs = try excludedLogicalSessionIDs()
        let estimatedTotal = estimatedCounts.total
        let manager = FileManager.default
        let root = (destinationRoot ?? manager.temporaryDirectory).standardizedFileURL
        try manager.createDirectory(at: root, withIntermediateDirectories: true)

        let exportDirectory = root.appendingPathComponent(
            PomoGemDataExportPolicy.directoryPrefix + UUID().uuidString.lowercased(),
            isDirectory: true
        )
        try manager.createDirectory(
            at: exportDirectory,
            withIntermediateDirectories: false,
            attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o700]
        )
        let partialURL = exportDirectory.appendingPathComponent(
            PomoGemDataExportPolicy.partialFilename,
            isDirectory: false
        )
        let finalURL = exportDirectory.appendingPathComponent(
            Self.filename(for: exportedAt),
            isDirectory: false
        )

        var handle: FileHandle?
        do {
            try Task.checkCancellation()
            guard manager.createFile(
                atPath: partialURL.path,
                contents: nil,
                attributes: [.protectionKey: FileProtectionType.complete, .posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let openedHandle = try FileHandle(forWritingTo: partialURL)
            handle = openedHandle
            let encoder = Self.makeEncoder()
            var completed = 0

            try Self.write("{\"format\":", to: openedHandle)
            try Self.writeEncoded(PomoGemDataExportPolicy.format, encoder: encoder, to: openedHandle)
            try Self.write(",\"schemaVersion\":\(PomoGemDataExportPolicy.schemaVersion)", to: openedHandle)
            try Self.write(",\"exportedAt\":", to: openedHandle)
            try Self.writeEncoded(exportedAt, encoder: encoder, to: openedHandle)
            try Self.write(",\"dateEncoding\":\"secondsSince1970\"", to: openedHandle)
            try Self.write(",\"binaryEncoding\":\"base64\"", to: openedHandle)
            try Self.write(",\"scope\":\"locallyAvailableExternalData\"", to: openedHandle)
            try Self.write(",\"excludedSources\":[\"screenTime\"]", to: openedHandle)
            try Self.write(",\"aggregatePolicy\":\"verifiedNonScreenTimeMembership\"", to: openedHandle)
            try Self.write(",\"app\":", to: openedHandle)
            try Self.writeEncoded(appInfo, encoder: encoder, to: openedHandle)
            try Self.write(",\"records\":{", to: openedHandle)

            let subjectCount = try writeCollection(
                key: "subjects",
                // Semantic key: the same Japanese is the Themes section header.
                displayName: String(
                    localized: "settings.export.collection.themes",
                    defaultValue: "取り組み",
                    table: "Settings",
                    comment: "Export progress: the collection being written (themes, lower case in English)"
                ),
                descriptor: FetchDescriptor<Subject>(sortBy: [
                    SortDescriptor(\Subject.createdAt),
                    SortDescriptor(\Subject.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: SubjectExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let sessionCount = try writeCollection(
                key: "studySessions",
                displayName: String(localized: "集中記録", table: "Settings", comment: "Export progress: the collection being written (focus sessions)"),
                descriptor: FetchDescriptor<StudySession>(sortBy: [
                    SortDescriptor(\StudySession.startAt),
                    SortDescriptor(\StudySession.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: { value in
                    !privateSessionIDs.contains(value.id) && ExternalStudyDataPolicy.allows(value)
                        ? StudySessionExportRecord(value) : nil
                }
            )
            try Self.write(",", to: openedHandle)
            let achievementCount = try writeCollection(
                key: "achievementStones",
                displayName: String(localized: "記念石", table: "Settings", comment: "Export progress: the collection being written (achievement stones)"),
                descriptor: FetchDescriptor<AchievementStone>(sortBy: [
                    SortDescriptor(\AchievementStone.createdAt),
                    SortDescriptor(\AchievementStone.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: AchievementStoneExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let aggregateCount = try writeSummaryCollection(
                key: "aggregatePebbles",
                displayName: String(localized: "結晶", table: "Settings", comment: "Export progress: the collection being written (crystals)"),
                descriptor: FetchDescriptor<AggregatePebble>(sortBy: [
                    SortDescriptor(\AggregatePebble.createdAt),
                    SortDescriptor(\AggregatePebble.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                excludedIDs: privateSessionIDs,
                membership: { value in
                    // A compact parent's totals do not retain record origins.
                    guard value.childAggregateIDs.isEmpty, value.childAggregateCount == 0 else { return nil }
                    return (value.sessionIDs, value.pebbleCount)
                },
                snapshot: { value, members -> AggregatePebbleExportRecord? in
                    guard let projection = ShareAggregateVisual(externallySharing: value.id, members: members)
                    else { return nil }
                    return AggregatePebbleExportRecord(value, publicProjection: projection, members: members)
                }
            )
            try Self.write(",", to: openedHandle)
            let stratumCount = try writeSummaryCollection(
                key: "legacyStrata",
                displayName: String(localized: "旧形式の地層", table: "Settings", comment: "Export progress: the collection being written (strata from an older version)"),
                descriptor: FetchDescriptor<Stratum>(sortBy: [
                    SortDescriptor(\Stratum.bakedAt),
                    SortDescriptor(\Stratum.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                excludedIDs: privateSessionIDs,
                membership: { ($0.sessionIDs, $0.pebbleCount) },
                snapshot: { value, members -> StratumExportRecord? in
                    guard let projection = ShareAggregateVisual(externallySharing: value.id, members: members)
                    else { return nil }
                    return StratumExportRecord(value, publicProjection: projection)
                }
            )
            try Self.write(",", to: openedHandle)
            let bedrockCount = try writeCollection(
                key: "legacyBedrocks",
                displayName: String(localized: "旧形式の岩盤", table: "Settings", comment: "Export progress: the collection being written (bedrock from an older version)"),
                descriptor: FetchDescriptor<Bedrock>(sortBy: [
                    SortDescriptor(\Bedrock.importedAt),
                    SortDescriptor(\Bedrock.hours)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: BedrockExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let gachaCount = try writeCollection(
                key: "gachaStates",
                displayName: String(localized: "旧形式の互換状態", table: "Settings", comment: "Export progress: the collection being written (compatibility state from an older version)"),
                descriptor: FetchDescriptor<GachaState>(sortBy: [
                    SortDescriptor(\GachaState.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: GachaStateExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let prefsCount = try writeCollection(
                key: "preferences",
                // Semantic key: the same Japanese is the Settings screen's title.
                displayName: String(
                    localized: "settings.export.collection.preferences",
                    defaultValue: "設定",
                    table: "Settings",
                    comment: "Export progress: the collection being written (settings, lower case in English)"
                ),
                descriptor: FetchDescriptor<Prefs>(sortBy: [
                    SortDescriptor(\Prefs.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: PrefsExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let resetCount = try writeCollection(
                key: "activityResetMarkers",
                displayName: String(localized: "リセット履歴", table: "Settings", comment: "Export progress: the collection being written (reset history)"),
                descriptor: FetchDescriptor<ActivityResetMarker>(sortBy: [
                    SortDescriptor(\ActivityResetMarker.resetAt),
                    SortDescriptor(\ActivityResetMarker.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: ActivityResetMarkerExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let timerCount = try writeCollection(
                key: "syncedFocusTimers",
                displayName: String(localized: "同期タイマー", table: "Settings", comment: "Export progress: the collection being written (synced timers)"),
                descriptor: FetchDescriptor<SyncedFocusTimer>(sortBy: [
                    SortDescriptor(\SyncedFocusTimer.updatedAt),
                    SortDescriptor(\SyncedFocusTimer.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: SyncedFocusTimerExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let claimCount = try writeCollection(
                key: "focusTimerDeviceClaims",
                displayName: String(localized: "タイマー端末引き継ぎ", table: "Settings", comment: "Export progress: the collection being written (timer handoffs between devices)"),
                descriptor: FetchDescriptor<FocusTimerDeviceClaim>(sortBy: [
                    SortDescriptor(\FocusTimerDeviceClaim.claimedAt),
                    SortDescriptor(\FocusTimerDeviceClaim.id)
                ]),
                encoder: encoder,
                handle: openedHandle,
                completed: &completed,
                estimatedTotal: estimatedTotal,
                progress: progress,
                snapshot: FocusTimerDeviceClaimExportRecord.init
            )
            try Self.write(",", to: openedHandle)
            let rareRewardPendingCount: Int
            if shouldIncludeRetainedRareRewardModels {
                rareRewardPendingCount = try writeCollection(
                    key: "rareRewardPendingCommits",
                    displayName: String(localized: "保留中の互換データ", table: "Settings", comment: "Export progress: the collection being written (pending compatibility data)"),
                    descriptor: FetchDescriptor<RareRewardPendingCommit>(sortBy: [
                        SortDescriptor(\RareRewardPendingCommit.createdAt),
                        SortDescriptor(\RareRewardPendingCommit.id)
                    ]),
                    encoder: encoder,
                    handle: openedHandle,
                    completed: &completed,
                    estimatedTotal: estimatedTotal,
                    progress: progress,
                    snapshot: RareRewardPendingCommitExportRecord.init
                )
            } else {
                try Self.write("\"rareRewardPendingCommits\":[]", to: openedHandle)
                rareRewardPendingCount = 0
            }
            try Self.write(",", to: openedHandle)
            let rareRewardCursorCount: Int
            if shouldIncludeRetainedRareRewardModels {
                rareRewardCursorCount = try writeCollection(
                    key: "rareRewardLedgerCursors",
                    displayName: String(localized: "互換台帳の同期位置", table: "Settings", comment: "Export progress: the collection being written (compatibility ledger sync positions)"),
                    descriptor: FetchDescriptor<RareRewardLedgerCursor>(sortBy: [
                        SortDescriptor(\RareRewardLedgerCursor.epochID),
                        SortDescriptor(\RareRewardLedgerCursor.revision),
                        SortDescriptor(\RareRewardLedgerCursor.id)
                    ]),
                    encoder: encoder,
                    handle: openedHandle,
                    completed: &completed,
                    estimatedTotal: estimatedTotal,
                    progress: progress,
                    snapshot: RareRewardLedgerCursorExportRecord.init
                )
            } else {
                try Self.write("\"rareRewardLedgerCursors\":[]", to: openedHandle)
                rareRewardCursorCount = 0
            }

            let actualCounts = PomoGemDataExportRecordCounts(
                subjects: subjectCount,
                studySessions: sessionCount,
                achievementStones: achievementCount,
                aggregatePebbles: aggregateCount,
                legacyStrata: stratumCount,
                legacyBedrocks: bedrockCount,
                gachaStates: gachaCount,
                preferences: prefsCount,
                activityResetMarkers: resetCount,
                syncedFocusTimers: timerCount,
                focusTimerDeviceClaims: claimCount,
                rareRewardPendingCommits: rareRewardPendingCount,
                rareRewardLedgerCursors: rareRewardCursorCount
            )
            progress(PomoGemDataExportProgress(
                phase: .finishing,
                completedRecords: completed,
                estimatedTotalRecords: estimatedTotal
            ))
            try Self.write("},\"recordCounts\":", to: openedHandle)
            try Self.writeEncoded(actualCounts, encoder: encoder, to: openedHandle)
            try Self.write("}", to: openedHandle)
            try Task.checkCancellation()
            try openedHandle.synchronize()
            try openedHandle.close()
            handle = nil
            try Task.checkCancellation()
            try manager.moveItem(at: partialURL, to: finalURL)

            return PomoGemDataExportResult(
                fileURL: finalURL,
                recordCounts: actualCounts,
                exportedAt: exportedAt
            )
        } catch {
            try? handle?.close()
            try? manager.removeItem(at: exportDirectory)
            throw error
        }
    }

    private func fetchRecordCounts(
        includesRetainedRareRewardModels: Bool
    ) throws -> PomoGemDataExportRecordCounts {
        let rareRewardPendingCount: Int
        let rareRewardCursorCount: Int
        if includesRetainedRareRewardModels {
            rareRewardPendingCount = try modelContext.fetchCount(
                FetchDescriptor<RareRewardPendingCommit>()
            )
            rareRewardCursorCount = try modelContext.fetchCount(
                FetchDescriptor<RareRewardLedgerCursor>()
            )
        } else {
            rareRewardPendingCount = 0
            rareRewardCursorCount = 0
        }
        return PomoGemDataExportRecordCounts(
            subjects: try modelContext.fetchCount(FetchDescriptor<Subject>()),
            studySessions: try modelContext.fetchCount(FetchDescriptor<StudySession>()),
            achievementStones: try modelContext.fetchCount(FetchDescriptor<AchievementStone>()),
            aggregatePebbles: try modelContext.fetchCount(FetchDescriptor<AggregatePebble>()),
            legacyStrata: try modelContext.fetchCount(FetchDescriptor<Stratum>()),
            legacyBedrocks: try modelContext.fetchCount(FetchDescriptor<Bedrock>()),
            gachaStates: try modelContext.fetchCount(FetchDescriptor<GachaState>()),
            preferences: try modelContext.fetchCount(FetchDescriptor<Prefs>()),
            activityResetMarkers: try modelContext.fetchCount(FetchDescriptor<ActivityResetMarker>()),
            syncedFocusTimers: try modelContext.fetchCount(FetchDescriptor<SyncedFocusTimer>()),
            focusTimerDeviceClaims: try modelContext.fetchCount(FetchDescriptor<FocusTimerDeviceClaim>()),
            rareRewardPendingCommits: rareRewardPendingCount,
            rareRewardLedgerCursors: rareRewardCursorCount
        )
    }

    private func writeCollection<Model, Record>(
        key: String,
        displayName: String,
        descriptor: FetchDescriptor<Model>,
        encoder: JSONEncoder,
        handle: FileHandle,
        completed: inout Int,
        estimatedTotal: Int,
        progress: @escaping ProgressHandler,
        snapshot: (Model) throws -> Record?
    ) throws -> Int where Model: PersistentModel, Record: Encodable {
        try writeRecords(
            key: key, displayName: displayName, encoder: encoder, handle: handle,
            completed: &completed, estimatedTotal: estimatedTotal, progress: progress
        ) { (emit: (Record) throws -> Void) in
            try modelContext.enumerate(descriptor, batchSize: PomoGemDataExportPolicy.batchSize) { model in
                try Task.checkCancellation()
                if let record = try snapshot(model) { try emit(record) }
            }
        }
    }

    /// Preserve the model order. Adjacent summaries can share one bounded
    /// membership fetch. A larger individual summary is checked in slices.
    private func writeSummaryCollection<Model, Record>(
        key: String,
        displayName: String,
        descriptor: FetchDescriptor<Model>,
        encoder: JSONEncoder,
        handle: FileHandle,
        completed: inout Int,
        estimatedTotal: Int,
        progress: @escaping ProgressHandler,
        excludedIDs: Set<UUID>,
        membership: (Model) -> (ids: [UUID], count: Int)?,
        snapshot: (Model, [StudySession]) -> Record?
    ) throws -> Int where Model: PersistentModel, Record: Encodable {
        let batchSize = PomoGemDataExportPolicy.batchSize
        return try writeRecords(
            key: key, displayName: displayName, encoder: encoder, handle: handle,
            completed: &completed, estimatedTotal: estimatedTotal, progress: progress
        ) { (emit: (Record) throws -> Void) in
            var pending: [(model: Model, ids: Set<UUID>)] = []
            var idCount = 0

            func flush() throws {
                guard !pending.isEmpty else { return }
                try Task.checkCancellation()
                // Never treat a truncated shared query as proof of membership.
                // Fall back to the individual bounded checks for dense duplicates
                // and for a single large summary spanning multiple batches.
                var shared: [(UUID, StudySession)]?
                if pending.count > 1 {
                    let ids = Array(Set(pending.flatMap(\.ids)))
                    shared = try fetchSummaryRows(ids, maximum: batchSize * 2)?.map { ($0.id, $0) }
                }
                for entry in pending {
                    guard let members = try publicSummaryMembers(entry.ids, shared: shared),
                          let record = snapshot(entry.model, members) else { continue }
                    try emit(record)
                }
                pending.removeAll(keepingCapacity: true)
                idCount = 0
            }

            try modelContext.enumerate(descriptor, batchSize: batchSize) { model in
                try Task.checkCancellation()
                guard let candidate = membership(model),
                      candidate.count >= Constants.Jar.minimumAggregateFanIn else { return }
                let ids = Set(candidate.ids)
                guard ids.count == candidate.count, ids.isDisjoint(with: excludedIDs) else { return }
                if idCount + ids.count > batchSize { try flush() }
                pending.append((model, ids))
                idCount += ids.count
                if idCount >= batchSize { try flush() }
            }
            try flush()
        }
    }

    private func writeRecords<Record: Encodable>(
        key: String,
        displayName: String,
        encoder: JSONEncoder,
        handle: FileHandle,
        completed: inout Int,
        estimatedTotal: Int,
        progress: @escaping ProgressHandler,
        enumerate: (_ emit: (Record) throws -> Void) throws -> Void
    ) throws -> Int {
        try Task.checkCancellation()
        try Self.write("\"\(key)\":[", to: handle)
        var collectionCount = 0
        var buffer = Data()
        let capacity = 64 * 1024
        func flush() throws {
            guard !buffer.isEmpty else { return }
            try Task.checkCancellation()
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        try enumerate { record in
            try Task.checkCancellation()
            let encoded = try encoder.encode(record)
            if collectionCount > 0 {
                if buffer.count == capacity { try flush() }
                buffer.append(0x2c) // comma
            }
            if encoded.count > capacity - buffer.count { try flush() }
            if encoded.count >= capacity {
                // A single large record already owns its encoded bytes.
                try handle.write(contentsOf: encoded)
            } else {
                buffer.append(encoded)
            }
            collectionCount += 1
            completed += 1
            if collectionCount.isMultiple(of: PomoGemDataExportPolicy.batchSize) {
                try flush()
                progress(PomoGemDataExportProgress(
                    phase: .writing(collectionName: displayName),
                    completedRecords: completed,
                    estimatedTotalRecords: estimatedTotal
                ))
            }
        }
        try flush()
        try Self.write("]", to: handle)
        progress(PomoGemDataExportProgress(
            phase: .writing(collectionName: displayName),
            completedRecords: completed,
            estimatedTotalRecords: estimatedTotal
        ))
        return collectionCount
    }

    private func fetchSummaryRows(_ ids: [UUID], maximum: Int) throws -> [StudySession]? {
        var descriptor = FetchDescriptor<StudySession>(predicate: #Predicate { ids.contains($0.id) })
        descriptor.fetchLimit = maximum + 1
        let rows = try modelContext.fetch(descriptor)
        return rows.count <= maximum ? rows : nil
    }

    /// Check every physical copy before choosing canonical records. A private,
    /// missing or over-limit member disqualifies only its own summaries.
    private func publicSummaryMembers(
        _ ids: Set<UUID>, shared: [(UUID, StudySession)]?
    ) throws -> [StudySession]? {
        let membership = Array(ids)
        var members: [StudySession] = []
        for offset in stride(from: 0, to: membership.count, by: PomoGemDataExportPolicy.batchSize) {
            try Task.checkCancellation()
            let batch = Array(membership[offset..<min(offset + PomoGemDataExportPolicy.batchSize, membership.count)])
            let maximum = batch.count * BoundedHistoryPolicy.maximumPhysicalRowsPerLogicalSession
            let rows: [StudySession]
            if let shared {
                rows = shared.compactMap { ids.contains($0.0) ? $0.1 : nil }
            } else {
                guard let fetched = try fetchSummaryRows(batch, maximum: maximum) else { return nil }
                rows = fetched
            }
            guard rows.count <= maximum,
                  rows.allSatisfy(ExternalStudyDataPolicy.allows) else { return nil }
            // Integrity filtering may drop the only copy of an ID. Recheck
            // membership on the exact projection that will be exported.
            let canonical = StudySessionSyncPolicy.canonicalSessions(from: rows)
            guard canonical.count == batch.count, Set(canonical.map(\.id)) == Set(batch) else { return nil }
            members.append(contentsOf: canonical)
        }
        return members
    }

    private func excludedLogicalSessionIDs() throws -> Set<UUID> {
        // One bounded pass retains only IDs, never the long-lived object graph.
        // A conflicting public copy must not reopen a private logical record.
        var excluded: Set<UUID> = []
        try modelContext.enumerate(FetchDescriptor<StudySession>(), batchSize: PomoGemDataExportPolicy.batchSize) { value in
            try Task.checkCancellation()
            if !ExternalStudyDataPolicy.allows(value) { excluded.insert(value.id) }
        }
        return excluded
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.dataEncodingStrategy = .base64
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func write<T: Encodable>(
        _ value: T,
        encoder: JSONEncoder,
        to handle: FileHandle
    ) throws {
        try handle.write(contentsOf: encoder.encode(value))
    }

    private static func writeEncoded<T: Encodable>(
        _ value: T,
        encoder: JSONEncoder,
        to handle: FileHandle
    ) throws {
        try write(value, encoder: encoder, to: handle)
    }

    private static func write(_ string: String, to handle: FileHandle) throws {
        guard let data = string.data(using: .utf8) else {
            throw CocoaError(.fileWriteInapplicableStringEncoding)
        }
        try handle.write(contentsOf: data)
    }

    private static func filename(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "pomogem-data-\(formatter.string(from: date)).json"
    }
}

private struct SubjectExportRecord: Encodable {
    let id: UUID
    let syncRecordID: UUID
    let contentRevision: Int
    let contentMutationID: UUID
    let name: String
    let colorHex: String
    let defaultFocusSeconds: Int?
    let sortOrder: Int
    let isArchived: Bool
    let deletedAt: Date?
    let createdAt: Date

    init(_ value: Subject) {
        id = value.id
        syncRecordID = value.syncRecordID
        contentRevision = value.contentRevision
        contentMutationID = value.contentMutationID
        name = value.name
        colorHex = value.colorHex
        defaultFocusSeconds = value.defaultFocusSeconds
        sortOrder = value.sortOrder
        isArchived = value.isArchived
        deletedAt = value.deletedAt
        createdAt = value.createdAt
    }
}

private struct StudySessionExportRecord: Encodable {
    let id: UUID
    let syncRecordID: UUID
    let dataEpochID: UUID?
    let subjectID: UUID?
    let subjectIDSnapshot: UUID?
    let subjectNameSnapshot: String
    let subjectColorHexSnapshot: String
    let startAt: Date
    let endAt: Date
    let seconds: Int
    let source: String
    let pebbleKind: String
    let grams: Int
    let deviceDayKey: String
    let rareRewardRuleVersion: Int?
    let rareRewardParticipated: Bool?
    let rareRewardCreditedGrams: Int?
    let rareRewardOutcomesRawValue: String?
    let isBaked: Bool

    init(_ value: StudySession) {
        id = value.id
        syncRecordID = value.syncRecordID
        dataEpochID = value.dataEpochID
        subjectID = value.subject?.id
        subjectIDSnapshot = value.subjectIDSnapshot
        subjectNameSnapshot = value.subjectNameSnapshot
        subjectColorHexSnapshot = value.subjectColorHexSnapshot
        startAt = value.startAt
        endAt = value.endAt
        seconds = value.seconds
        source = value.effectiveSource.rawValue
        pebbleKind = value.pebbleKind.rawValue
        grams = value.grams
        deviceDayKey = value.deviceDayKey
        rareRewardRuleVersion = value.rareRewardRuleVersion
        rareRewardParticipated = value.rareRewardParticipated
        rareRewardCreditedGrams = value.rareRewardCreditedGrams
        rareRewardOutcomesRawValue = value.rareRewardOutcomesRawValue
        isBaked = value.isBaked
    }
}

private struct AchievementStoneExportRecord: Encodable {
    let id: UUID
    let syncRecordID: UUID
    let dataEpochID: UUID?
    let subjectID: UUID?
    let subjectNameSnapshot: String
    let subjectColorHexSnapshot: String
    let kind: String
    let note: String
    let achievedAt: Date
    let createdAt: Date
    let revision: Int
    let deletedAt: Date?
    let deletionMutationID: UUID?
    let deletionRevision: Int
    let restoredDeletionMutationID: UUID?
    let updatedAt: Date

    init(_ value: AchievementStone) {
        id = value.id
        syncRecordID = value.syncRecordID
        dataEpochID = value.dataEpochID
        subjectID = value.subject?.id
        subjectNameSnapshot = value.subjectNameSnapshot
        subjectColorHexSnapshot = value.subjectColorHexSnapshot
        kind = value.kind.rawValue
        note = value.note
        achievedAt = value.achievedAt
        createdAt = value.createdAt
        revision = value.revision
        deletedAt = value.deletedAt
        deletionMutationID = value.deletionMutationID
        deletionRevision = value.deletionRevision
        restoredDeletionMutationID = value.restoredDeletionMutationID
        updatedAt = value.updatedAt
    }
}

private struct AggregatePebbleExportRecord: Encodable {
    let id: UUID
    let dataEpochID: UUID?
    let createdAt: Date
    let level: Int
    let pebbleCount: Int
    let childAggregateCount: Int
    let grams: Int
    let measuredPebbleCount: Int
    let manualPebbleCount: Int
    let goldPebbleCount: Int
    let prismPebbleCount: Int
    let colorMixJSON: String
    let subjectMixJSON: String
    let periodStart: Date
    let periodEnd: Date
    let sessionIDsJSON: String
    let childAggregateIDsJSON: String
    let parentAggregateID: UUID?

    init(_ value: AggregatePebble, publicProjection: ShareAggregateVisual, members: [StudySession]) {
        id = value.id
        dataEpochID = value.dataEpochID
        createdAt = publicProjection.createdAt
        level = publicProjection.level
        pebbleCount = publicProjection.pebbleCount
        childAggregateCount = 0
        grams = publicProjection.grams
        measuredPebbleCount = publicProjection.measuredPebbleCount
        manualPebbleCount = publicProjection.manualPebbleCount
        goldPebbleCount = publicProjection.goldPebbleCount
        prismPebbleCount = publicProjection.prismPebbleCount
        colorMixJSON = StrataMath.encodeColorMix(publicProjection.colorMix)
        subjectMixJSON = StrataMath.encodeSubjectMix(publicProjection.subjectMix)
        periodStart = members.map(\.startAt).min() ?? publicProjection.createdAt
        periodEnd = publicProjection.createdAt
        sessionIDsJSON = PomoGemDataExportPolicy.encodeSessionIDs(publicProjection.sessionIDs)
        childAggregateIDsJSON = "[]"
        parentAggregateID = nil
    }
}

private struct StratumExportRecord: Encodable {
    let id: UUID
    let dataEpochID: UUID?
    let bakedAt: Date
    let pebbleCount: Int
    let colorMixJSON: String
    let monthLabel: String
    let sessionIDsJSON: String
    let grams: Int

    init(_ value: Stratum, publicProjection: ShareAggregateVisual) {
        id = value.id
        dataEpochID = value.dataEpochID
        bakedAt = publicProjection.createdAt
        pebbleCount = publicProjection.pebbleCount
        colorMixJSON = StrataMath.encodeColorMix(publicProjection.colorMix)
        monthLabel = StrataMath.monthLabel(for: publicProjection.createdAt)
        sessionIDsJSON = PomoGemDataExportPolicy.encodeSessionIDs(publicProjection.sessionIDs)
        grams = publicProjection.grams
    }
}

private struct BedrockExportRecord: Encodable {
    let dataEpochID: UUID?
    let hours: Int
    let importedAt: Date

    init(_ value: Bedrock) {
        dataEpochID = value.dataEpochID
        hours = value.hours
        importedAt = value.importedAt
    }
}

private struct GachaStateExportRecord: Encodable {
    let id: UUID
    let dataEpochID: UUID?
    let sinceLastGold: Int
    let rewardCreditGrams: Int

    init(_ value: GachaState) {
        id = value.id
        dataEpochID = value.dataEpochID
        sinceLastGold = value.sinceLastGold
        rewardCreditGrams = value.rewardCreditGrams
    }
}

private struct PrefsExportRecord: Encodable {
    let id: UUID
    let syncRecordID: UUID
    let settingsWriterID: String
    let soundRevision: Int
    let soundMutationID: UUID?
    let hapticsRevision: Int
    let hapticsMutationID: UUID?
    let timerCompletionSoundRevision: Int
    let timerCompletionSoundMutationID: UUID?
    let timerCompletionHapticRevision: Int
    let timerCompletionHapticMutationID: UUID?
    let rareRewardRevision: Int
    let rareRewardMutationID: UUID?
    let reminderEnabledRevision: Int
    let reminderEnabledMutationID: UUID?
    let reminderTimeRevision: Int
    let reminderTimeMutationID: UUID?
    let shareIncludesManualRevision: Int
    let shareIncludesManualMutationID: UUID?
    let externalThemeRevision: Int
    let externalThemeMutationID: UUID?
    let keepScreenAwakeRevision: Int
    let keepScreenAwakeMutationID: UUID?
    let preferredFocusMinutesRevision: Int
    let preferredFocusMinutesMutationID: UUID?
    let timerDisplayModeRevision: Int
    let timerDisplayModeMutationID: UUID?
    let usagePurposeRevision: Int
    let usagePurposeMutationID: UUID?
    let activityEpochID: UUID?
    let manualDayKey: String
    let manualUsedToday: Int
    let soundOn: Bool
    let hapticsOn: Bool
    let timerCompletionSoundRawValue: String
    let timerCompletionHapticRawValue: String
    let rareRewardModeRawValue: String
    let rareRewardModeUpdatedAt: Date?
    let reminderEnabled: Bool
    let reminderHour: Int
    let reminderMinute: Int
    let shareIncludesManual: Bool
    let showsThemeNameExternally: Bool
    /// Historical synchronized field, intentionally ignored as an entitlement.
    let legacyIsProIgnored: Bool
    let keepScreenAwake: Bool
    let preferredFocusMinutes: Int
    let preferredFocusSeconds: Int?
    let preferredFocusSecondsMutationID: UUID?
    let timerDisplayModeRawValue: String
    let hasCompletedOnboarding: Bool
    let usagePurposeRawValue: String
    let usagePurposeUpdatedAt: Date?
    let hasEverImportedBedrock: Bool
    let hasCompletedInitialSubjectSeed: Bool

    init(_ value: Prefs) {
        id = value.id
        syncRecordID = value.syncRecordID
        settingsWriterID = value.settingsWriterID
        soundRevision = value.soundRevision
        soundMutationID = value.soundMutationID
        hapticsRevision = value.hapticsRevision
        hapticsMutationID = value.hapticsMutationID
        timerCompletionSoundRevision = value.timerCompletionSoundRevision
        timerCompletionSoundMutationID = value.timerCompletionSoundMutationID
        timerCompletionHapticRevision = value.timerCompletionHapticRevision
        timerCompletionHapticMutationID = value.timerCompletionHapticMutationID
        rareRewardRevision = value.rareRewardRevision
        rareRewardMutationID = value.rareRewardMutationID
        reminderEnabledRevision = value.reminderEnabledRevision
        reminderEnabledMutationID = value.reminderEnabledMutationID
        reminderTimeRevision = value.reminderTimeRevision
        reminderTimeMutationID = value.reminderTimeMutationID
        shareIncludesManualRevision = value.shareIncludesManualRevision
        shareIncludesManualMutationID = value.shareIncludesManualMutationID
        externalThemeRevision = value.externalThemeRevision
        externalThemeMutationID = value.externalThemeMutationID
        keepScreenAwakeRevision = value.keepScreenAwakeRevision
        keepScreenAwakeMutationID = value.keepScreenAwakeMutationID
        preferredFocusMinutesRevision = value.preferredFocusMinutesRevision
        preferredFocusMinutesMutationID = value.preferredFocusMinutesMutationID
        timerDisplayModeRevision = value.timerDisplayModeRevision
        timerDisplayModeMutationID = value.timerDisplayModeMutationID
        usagePurposeRevision = value.usagePurposeRevision
        usagePurposeMutationID = value.usagePurposeMutationID
        activityEpochID = value.activityEpochID
        manualDayKey = value.manualDayKey
        manualUsedToday = value.manualUsedToday
        soundOn = value.soundOn
        hapticsOn = value.hapticsOn
        timerCompletionSoundRawValue = value.timerCompletionSoundRawValue
        timerCompletionHapticRawValue = value.timerCompletionHapticRawValue
        rareRewardModeRawValue = value.rareRewardModeRawValue
        rareRewardModeUpdatedAt = value.rareRewardModeUpdatedAt
        reminderEnabled = value.reminderEnabled
        reminderHour = value.reminderHour
        reminderMinute = value.reminderMinute
        shareIncludesManual = value.shareIncludesManual
        showsThemeNameExternally = value.showsThemeNameExternally
        legacyIsProIgnored = false
        keepScreenAwake = value.keepScreenAwake
        preferredFocusMinutes = value.preferredFocusMinutes
        preferredFocusSeconds = value.preferredFocusSeconds
        preferredFocusSecondsMutationID = value.preferredFocusSecondsMutationID
        timerDisplayModeRawValue = value.timerDisplayModeRawValue
        hasCompletedOnboarding = value.hasCompletedOnboarding
        usagePurposeRawValue = value.usagePurposeRawValue
        usagePurposeUpdatedAt = value.usagePurposeUpdatedAt
        hasEverImportedBedrock = value.hasEverImportedBedrock
        hasCompletedInitialSubjectSeed = value.hasCompletedInitialSubjectSeed
    }
}

private struct ActivityResetMarkerExportRecord: Encodable {
    let id: UUID
    let epochID: UUID
    let sequence: Int
    let resetAt: Date
    let writerDeviceID: String

    init(_ value: ActivityResetMarker) {
        id = value.id
        epochID = value.epochID
        sequence = value.sequence
        resetAt = value.resetAt
        writerDeviceID = value.writerDeviceID
    }
}

private struct SyncedFocusTimerExportRecord: Encodable {
    let id: UUID
    let dataEpochID: UUID?
    let sessionID: UUID
    let statusRaw: String
    let payloadDataBase64: Data
    let startedAt: Date
    let scheduledEndAt: Date?
    let updatedAt: Date
    let terminalAt: Date?
    let revision: Int
    let ownershipSequence: Int
    let writerDeviceID: String

    init(_ value: SyncedFocusTimer) {
        id = value.id
        dataEpochID = value.dataEpochID
        sessionID = value.sessionID
        statusRaw = value.statusRaw
        payloadDataBase64 = value.payloadData
        startedAt = value.startedAt
        scheduledEndAt = value.scheduledEndAt
        updatedAt = value.updatedAt
        terminalAt = value.terminalAt
        revision = value.revision
        ownershipSequence = value.ownershipSequence
        writerDeviceID = value.writerDeviceID
    }
}

private struct FocusTimerDeviceClaimExportRecord: Encodable {
    let id: UUID
    let syncRecordID: UUID
    let dataEpochID: UUID?
    let sessionID: UUID
    let deviceID: String
    let sequence: Int
    let claimedAt: Date
    let releasedAt: Date?

    init(_ value: FocusTimerDeviceClaim) {
        id = value.id
        syncRecordID = value.syncRecordID
        dataEpochID = value.dataEpochID
        sessionID = value.sessionID
        deviceID = value.deviceID
        sequence = value.sequence
        claimedAt = value.claimedAt
        releasedAt = value.releasedAt
    }
}

private struct RareRewardPendingCommitExportRecord: Encodable {
    let id: UUID
    let dataEpochID: UUID?
    let epochID: UUID
    let sessionID: UUID
    let sourceRawValue: String
    let completedSeconds: Int
    let completedGrams: Int
    let modeRawValue: String
    let migrationFingerprint: String
    let migrationTotalCreditedGrams: Int
    let migrationSinceLastGold: Int
    let migrationSeedRawValue: String
    let createdAt: Date

    init(_ value: RareRewardPendingCommit) {
        id = value.id
        dataEpochID = value.dataEpochID
        epochID = value.epochID
        sessionID = value.sessionID
        sourceRawValue = value.sourceRawValue
        completedSeconds = value.completedSeconds
        completedGrams = value.completedGrams
        modeRawValue = value.modeRawValue
        migrationFingerprint = value.migrationFingerprint
        migrationTotalCreditedGrams = value.migrationTotalCreditedGrams
        migrationSinceLastGold = value.migrationSinceLastGold
        migrationSeedRawValue = value.migrationSeedRawValue
        createdAt = value.createdAt
    }
}

private struct RareRewardLedgerCursorExportRecord: Encodable {
    let id: UUID
    let dataEpochID: UUID?
    let epochID: UUID
    let migrationFingerprint: String
    let migrationTotalCreditedGrams: Int
    let migrationSinceLastGold: Int
    let seedRawValue: String
    let totalCreditedGrams: Int
    let creditRemainderGrams: Int
    let nextOrdinal: Int64
    let sinceLastGold: Int
    let revision: Int64
    let updatedAt: Date

    init(_ value: RareRewardLedgerCursor) {
        id = value.id
        dataEpochID = value.dataEpochID
        epochID = value.epochID
        migrationFingerprint = value.migrationFingerprint
        migrationTotalCreditedGrams = value.migrationTotalCreditedGrams
        migrationSinceLastGold = value.migrationSinceLastGold
        seedRawValue = value.seedRawValue
        totalCreditedGrams = value.totalCreditedGrams
        creditRemainderGrams = value.creditRemainderGrams
        nextOrdinal = value.nextOrdinal
        sinceLastGold = value.sinceLastGold
        revision = value.revision
        updatedAt = value.updatedAt
    }
}
