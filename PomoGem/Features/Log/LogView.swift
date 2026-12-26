import Accessibility
import Charts
import SwiftData
import SwiftUI

/// Shared, hard-bounded query contract for history-heavy destinations.
///
/// The active bottle already keeps exact lifetime mass in decimal aggregate
/// roots. History screens must not instantiate every original StudySession to
/// draw a chart or card. Every descriptor below either has a narrow date/ID
/// predicate or a fixed limit; callers disclose whenever the `limit + 1`
/// sentinel proves that a page is partial.
enum BoundedHistoryPolicy {
    static let periodSessionLimit = 2_048
    static let recentSessionLimit = 30
    static let achievementLimit = 60
    static let aggregateRootLimit = 64
    static let legacyAggregateLimit = 16
    static let shareLooseSessionLimit = 256
    static let aggregateMemberSessionLimit = 64
    /// Session maintenance also refuses to reason about a larger physical
    /// replica set in one slice. Read paths use the same ceiling and fail
    /// closed instead of selecting a winner from an arbitrary prefix.
    static let maximumPhysicalRowsPerLogicalSession = 256
    private static let maximumRowsPerBatch = 8_192
    static let finiteIntervalSessionRowLimit = 100_000
    static let weeklySessionRowLimit = 16_384

    struct ResolvedSessionPage {
        let sessions: [StudySession]
        let isPartial: Bool
        let scannedPhysicalRowCount: Int
        let boundaryIsProven: Bool
    }

    enum SessionPageResolutionMode: Equatable {
        case failClosed
        /// Home may present a clearly disclosed lower bound while maintenance
        /// retries. Oversized groups are omitted rather than guessed.
        case lowerBound
    }

    enum SessionResolutionError: Error, LocalizedError, Equatable {
        case candidateScanLimitExceeded
        case logicalReplicaLimitExceeded
        case unsupportedInterval

        var errorDescription: String? {
            switch self {
            case .candidateScanLimitExceeded:
                String(localized: "同期中の記録が多いため、安全な表示範囲を確定できませんでした。", table: "Log")
            case .logicalReplicaLimitExceeded:
                String(localized: "同じ記録の同期コピーが多いため、安全な内容を確定できませんでした。", table: "Log")
            case .unsupportedInterval:
                String(localized: "一度に確認できる記録期間を超えています。", table: "Log")
            }
        }
    }

    static func latestResetMarkerDescriptor(
        now: Date = .now
    ) -> FetchDescriptor<ActivityResetMarker> {
        ActivityResetPolicy.currentMarkerDescriptor(now: now)
    }

    static func sessionDescriptor(
        epochID: UUID?,
        start: Date? = nil,
        end: Date? = nil,
        onlyUnbaked: Bool = false,
        order: SortOrder = .reverse,
        limit: Int
    ) -> FetchDescriptor<StudySession> {
        let predicate: Predicate<StudySession>
        switch (epochID, start, end, onlyUnbaked) {
        case let (.some(epoch), .some(start), .some(end), false):
            predicate = #Predicate {
                $0.dataEpochID == epoch && $0.endAt >= start && $0.endAt < end
            }
        case let (.none, .some(start), .some(end), false):
            predicate = #Predicate {
                $0.dataEpochID == nil && $0.endAt >= start && $0.endAt < end
            }
        case let (.some(epoch), .some(start), .none, false):
            predicate = #Predicate { $0.dataEpochID == epoch && $0.endAt >= start }
        case let (.none, .some(start), .none, false):
            predicate = #Predicate { $0.dataEpochID == nil && $0.endAt >= start }
        case let (.some(epoch), .none, .none, true):
            // `onlyUnbaked` is retained as a source-compatible request for a
            // bounded loose *candidate* page. Exact exclusion is performed
            // against local AggregatePebble membership after this fetch.
            predicate = #Predicate { $0.dataEpochID == epoch }
        case (.none, .none, .none, true):
            predicate = #Predicate { $0.dataEpochID == nil }
        case let (.some(epoch), .none, .none, false):
            predicate = #Predicate { $0.dataEpochID == epoch }
        case (.none, .none, .none, false):
            predicate = #Predicate { $0.dataEpochID == nil }
        default:
            // No current caller needs an end-only or date-bounded unbaked
            // query. Returning an impossible predicate is safer than silently
            // widening a future malformed request to the entire store.
            predicate = #Predicate { _ in false }
        }
        var descriptor = FetchDescriptor<StudySession>(
            predicate: predicate,
            sortBy: [
                SortDescriptor(\StudySession.endAt, order: order),
                SortDescriptor(\StudySession.id, order: order),
                SortDescriptor(\StudySession.syncRecordID, order: order)
            ]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    /// Count-only descriptor. `ModelContext.fetchCount` executes this in the
    /// store and does not instantiate the matching StudySession objects.
    static func sessionCountDescriptor(epochID: UUID?) -> FetchDescriptor<StudySession> {
        if let epochID {
            return FetchDescriptor<StudySession>(
                predicate: #Predicate { $0.dataEpochID == epochID }
            )
        }
        return FetchDescriptor<StudySession>(
            predicate: #Predicate { $0.dataEpochID == nil }
        )
    }

    static func sessionDescriptor(
        id: UUID,
        epochID: UUID?,
        limit: Int = maximumPhysicalRowsPerLogicalSession + 1
    ) -> FetchDescriptor<StudySession> {
        let predicate: Predicate<StudySession>
        if let epochID {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == epochID }
        } else {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == nil }
        }
        var descriptor = FetchDescriptor<StudySession>(
            predicate: predicate,
            sortBy: [SortDescriptor(\StudySession.endAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    /// Resolves every supported physical copy for one logical completion.
    /// The extra row is a sentinel; reaching it means that choosing any value
    /// would depend on an unseen copy, so the caller must fail closed.
    static func resolvedSession(
        id: UUID,
        epochID: UUID?,
        context: ModelContext
    ) throws -> StudySession? {
        let rows = try context.fetch(sessionDescriptor(id: id, epochID: epochID))
        guard rows.count <= maximumPhysicalRowsPerLogicalSession else {
            throw SessionResolutionError.logicalReplicaLimitExceeded
        }
        return StudySessionSyncPolicy.canonicalSession(from: rows)
    }

    /// Returns a logical page, not a physical-row page. Candidate overfetch is
    /// deliberately large enough for one maximum-sized duplicate run and for
    /// ordinary two-copy convergence. Every candidate ID is then exact-read
    /// before date membership and the logical limit are applied.
    static func resolvedSessionPage(
        context: ModelContext,
        epochID: UUID?,
        start: Date? = nil,
        end: Date? = nil,
        onlyUnbaked: Bool = false,
        order: SortOrder = .reverse,
        logicalLimit: Int,
        maximumCandidateRows: Int? = nil,
        mode: SessionPageResolutionMode = .failClosed
    ) throws -> ResolvedSessionPage {
        let limit = max(1, logicalLimit)
        let scanLimit = max(
            1,
            maximumCandidateRows
                ?? maximumSessionCandidateRows(forLogicalLimit: limit)
        )
        let pageSize = min(256, scanLimit)
        var cursor: SessionPhysicalCursor?
        var scanned = 0
        var reachedRawEnd = false
        var exactResolvedIDs = Set<UUID>()
        var unsupportedOnlyCandidateIDs = Set<UUID>()
        var oversizedLogicalGroupIDs = Set<UUID>()
        var resolvedByID: [UUID: StudySession] = [:]

        while scanned < scanLimit {
            try Task.checkCancellation()
            // Extent reads need only one exact edge. Start with that row
            // plus the partial-page sentinel. If a conflicting copy or
            // unsupported row leaves the edge unproved, continue with
            // the original page before advancing. Otherwise a two-row
            // probe could pull row 257 into the first 256-row decision.
            let initialEdge = cursor == nil && limit == 1
            let remainingInPage = pageSize - (scanned % pageSize)
            let fetchLimit = min(initialEdge ? 2 : remainingInPage, scanLimit - scanned)
            let descriptor: FetchDescriptor<StudySession>
            if let cursor {
                descriptor = sessionDescriptor(
                    epochID: epochID,
                    start: start,
                    end: end,
                    order: order,
                    after: cursor,
                    limit: fetchLimit
                )
            } else {
                descriptor = sessionDescriptor(
                    epochID: epochID,
                    start: start,
                    end: end,
                    onlyUnbaked: onlyUnbaked,
                    order: order,
                    limit: fetchLimit
                )
            }
            let physicalPage = try context.fetch(descriptor)
            reachedRawEnd = physicalPage.count < fetchLimit
            scanned = NonnegativeIntPolicy.adding(
                scanned,
                physicalPage.count,
                maximum: scanLimit
            )
            var newlySupportedCandidateIDs = Set<UUID>()
            for row in physicalPage {
                guard StudySessionIntegrityPolicy.isSupported(row) else {
                    if !exactResolvedIDs.contains(row.id) {
                        unsupportedOnlyCandidateIDs.insert(row.id)
                    }
                    continue
                }
                unsupportedOnlyCandidateIDs.remove(row.id)
                guard exactResolvedIDs.insert(row.id).inserted else { continue }
                newlySupportedCandidateIDs.insert(row.id)
            }
            let batch = try resolvedSessionBatch(
                candidateIDs: newlySupportedCandidateIDs,
                epochID: epochID,
                context: context
            )
            if !batch.oversizedLogicalGroupIDs.isEmpty,
               mode == .failClosed {
                throw SessionResolutionError.logicalReplicaLimitExceeded
            }
            resolvedByID.merge(batch.sessionsByID) { _, newest in newest }
            oversizedLogicalGroupIDs.formUnion(
                batch.oversizedLogicalGroupIDs
            )

            if reachedRawEnd {
                // With the entire physical predicate exhausted, IDs observed
                // only as unsupported rows cannot have an eligible canonical
                // copy in this window. No exact lookup is needed for them.
                unsupportedOnlyCandidateIDs.removeAll()
            }
            let hasUnresolvedLogicalGroup = !unsupportedOnlyCandidateIDs.isEmpty
                || !oversizedLogicalGroupIDs.isEmpty

            // Sorting is only useful when a boundary can be proved or this
            // is the final page. The in-window count cannot exceed this
            // unfiltered count, even if some winners moved out of range.
            if !reachedRawEnd, let edge = physicalPage.last,
               hasUnresolvedLogicalGroup || resolvedByID.count < limit {
                cursor = SessionPhysicalCursor(edge)
                continue
            }
            let resolved = presentedSessions(resolvedByID.values, start: start, end: end, order: order)
            guard !reachedRawEnd, let edge = physicalPage.last else {
                return ResolvedSessionPage(
                    sessions: Array(resolved.prefix(limit)),
                    isPartial: hasUnresolvedLogicalGroup || resolved.count > limit,
                    scannedPhysicalRowCount: scanned,
                    boundaryIsProven: !hasUnresolvedLogicalGroup
                )
            }
            // Two rows may be copies of a single logical record. In that
            // case keep reading to avoid reporting a spurious partial page.
            if resolved.count >= limit,
               !initialEdge || resolved.count > limit || scanned == scanLimit,
               rawEdgeHasPassed(
                    edge,
                    canonicalBoundary: resolved[limit - 1],
                    order: order
               ) {
                return ResolvedSessionPage(
                    sessions: Array(resolved.prefix(limit)),
                    // Unscanned physical rows might all be redundant or
                    // unsupported, so this is intentionally conservative.
                    isPartial: true,
                    scannedPhysicalRowCount: scanned,
                    boundaryIsProven: true
                )
            }
            cursor = SessionPhysicalCursor(edge)
        }

        // Distinguish an exact raw end at the cap from one more unseen row
        // without widening the accepted scan. A non-empty sentinel cannot be
        // interpreted safely and therefore remains fail-closed.
        if let cursor {
            let sentinel = try context.fetch(sessionDescriptor(
                epochID: epochID,
                start: start,
                end: end,
                order: order,
                after: cursor,
                limit: 1
            ))
            if sentinel.isEmpty {
                unsupportedOnlyCandidateIDs.removeAll()
                let hasUnresolvedLogicalGroup = !oversizedLogicalGroupIDs.isEmpty
                let resolved = presentedSessions(resolvedByID.values, start: start, end: end, order: order)
                return ResolvedSessionPage(
                    sessions: Array(resolved.prefix(limit)),
                    isPartial: hasUnresolvedLogicalGroup || resolved.count > limit,
                    scannedPhysicalRowCount: scanned,
                    boundaryIsProven: !hasUnresolvedLogicalGroup
                )
            }
        }
        if mode == .lowerBound {
            let resolved = presentedSessions(resolvedByID.values, start: start, end: end, order: order)
            return ResolvedSessionPage(
                sessions: Array(resolved.prefix(limit)),
                isPartial: true,
                scannedPhysicalRowCount: scanned,
                boundaryIsProven: false
            )
        }
        throw SessionResolutionError.candidateScanLimitExceeded
    }

    /// Exact finite-period accounting. Only logical IDs discovered in the
    /// requested week/month/year are expanded beyond its date boundary; the
    /// canonical winner is then tested against the interval. This fixes a
    /// loser-inside/winner-outside copy without scanning lifetime history.
    static func resolvedSessionsInFiniteInterval(
        context: ModelContext,
        epochID: UUID?,
        interval: DateInterval,
        maximumPhysicalRows: Int
    ) throws -> [StudySession] {
        let maximumDuration: TimeInterval = 370 * 24 * 60 * 60
        guard interval.duration > 0,
              interval.duration <= maximumDuration,
              maximumPhysicalRows > 0
        else { throw SessionResolutionError.unsupportedInterval }

        let descriptor = sessionDescriptor(
            epochID: epochID,
            start: interval.start,
            end: interval.end,
            order: .forward,
            limit: NonnegativeIntPolicy.adding(maximumPhysicalRows, 1)
        )
        var scanned = 0
        var candidateIDs = Set<UUID>()
        try context.enumerate(descriptor, batchSize: min(256, maximumPhysicalRows)) {
            session in
            try Task.checkCancellation()
            scanned = NonnegativeIntPolicy.adding(scanned, 1)
            guard scanned <= maximumPhysicalRows else {
                throw SessionResolutionError.candidateScanLimitExceeded
            }
            // With the whole finite predicate scanned, an ID observed only as
            // unsupported cannot have an eligible in-window canonical row.
            if StudySessionIntegrityPolicy.isSupported(session) {
                candidateIDs.insert(session.id)
            }
        }
        let batch = try resolvedSessionBatch(
            candidateIDs: candidateIDs,
            epochID: epochID,
            context: context,
            maximumIDsPerBatch: finiteIntervalBatchSize(scannedRows: scanned, logicalIDs: candidateIDs.count)
        )
        guard batch.oversizedLogicalGroupIDs.isEmpty else {
            throw SessionResolutionError.logicalReplicaLimitExceeded
        }
        return presentedSessions(
            batch.sessionsByID.values, start: interval.start, end: interval.end, order: .forward
        )
    }

    /// A year can span thousands of logical IDs. Each exact lookup can scan
    /// the store, so group more IDs when copies are sparse. Estimate density
    /// from the bounded scan, rounding up and leaving room for other predicate
    /// parameters. This is only a query-size hint: copies outside the interval
    /// still count toward both limits and can trigger a split or rejection.
    static func finiteIntervalBatchSize(scannedRows: Int, logicalIDs: Int) -> Int {
        guard logicalIDs > 0, scannedRows > 0 else { return 256 }
        let copiesPerID = 1 + (scannedRows - 1) / logicalIDs
        return min(768, max(256, maximumRowsPerBatch / copiesPerID))
    }

    static func maximumSessionCandidateRows(forLogicalLimit rawLimit: Int) -> Int {
        let limit = max(1, rawLimit)
        let duplicateRunCapacity = NonnegativeIntPolicy.adding(
            limit,
            maximumPhysicalRowsPerLogicalSession
        )
        let ordinaryReplicaCapacity = NonnegativeIntPolicy.adding(
            NonnegativeIntPolicy.multiplying(limit, 2),
            1
        )
        return max(duplicateRunCapacity, ordinaryReplicaCapacity)
    }

    private struct SessionPhysicalCursor {
        let endAt: Date
        let id: UUID
        let syncRecordID: UUID

        init(_ session: StudySession) {
            endAt = session.endAt
            id = session.id
            syncRecordID = session.syncRecordID
        }
    }

    private static func sessionDescriptor(
        epochID: UUID?,
        start: Date?,
        end: Date?,
        order: SortOrder,
        after cursor: SessionPhysicalCursor,
        limit: Int
    ) -> FetchDescriptor<StudySession> {
        let cursorEnd = cursor.endAt
        let cursorID = cursor.id
        let cursorRecordID = cursor.syncRecordID
        let predicate: Predicate<StudySession>

        if let epochID {
            if let start, let end {
                if order == .forward {
                    predicate = #Predicate {
                        $0.dataEpochID == epochID
                            && $0.endAt >= start && $0.endAt < end
                            && ($0.endAt > cursorEnd
                                || ($0.endAt == cursorEnd && $0.id > cursorID)
                                || ($0.endAt == cursorEnd && $0.id == cursorID
                                    && $0.syncRecordID > cursorRecordID))
                    }
                } else {
                    predicate = #Predicate {
                        $0.dataEpochID == epochID
                            && $0.endAt >= start && $0.endAt < end
                            && ($0.endAt < cursorEnd
                                || ($0.endAt == cursorEnd && $0.id < cursorID)
                                || ($0.endAt == cursorEnd && $0.id == cursorID
                                    && $0.syncRecordID < cursorRecordID))
                    }
                }
            } else if let start {
                if order == .forward {
                    predicate = #Predicate {
                        $0.dataEpochID == epochID && $0.endAt >= start
                            && ($0.endAt > cursorEnd
                                || ($0.endAt == cursorEnd && $0.id > cursorID)
                                || ($0.endAt == cursorEnd && $0.id == cursorID
                                    && $0.syncRecordID > cursorRecordID))
                    }
                } else {
                    predicate = #Predicate {
                        $0.dataEpochID == epochID && $0.endAt >= start
                            && ($0.endAt < cursorEnd
                                || ($0.endAt == cursorEnd && $0.id < cursorID)
                                || ($0.endAt == cursorEnd && $0.id == cursorID
                                    && $0.syncRecordID < cursorRecordID))
                    }
                }
            } else if end == nil {
                if order == .forward {
                    predicate = #Predicate {
                        $0.dataEpochID == epochID
                            && ($0.endAt > cursorEnd
                                || ($0.endAt == cursorEnd && $0.id > cursorID)
                                || ($0.endAt == cursorEnd && $0.id == cursorID
                                    && $0.syncRecordID > cursorRecordID))
                    }
                } else {
                    predicate = #Predicate {
                        $0.dataEpochID == epochID
                            && ($0.endAt < cursorEnd
                                || ($0.endAt == cursorEnd && $0.id < cursorID)
                                || ($0.endAt == cursorEnd && $0.id == cursorID
                                    && $0.syncRecordID < cursorRecordID))
                    }
                }
            } else {
                predicate = #Predicate { _ in false }
            }
        } else if let start, let end {
            if order == .forward {
                predicate = #Predicate {
                    $0.dataEpochID == nil
                        && $0.endAt >= start && $0.endAt < end
                        && ($0.endAt > cursorEnd
                            || ($0.endAt == cursorEnd && $0.id > cursorID)
                            || ($0.endAt == cursorEnd && $0.id == cursorID
                                && $0.syncRecordID > cursorRecordID))
                }
            } else {
                predicate = #Predicate {
                    $0.dataEpochID == nil
                        && $0.endAt >= start && $0.endAt < end
                        && ($0.endAt < cursorEnd
                            || ($0.endAt == cursorEnd && $0.id < cursorID)
                            || ($0.endAt == cursorEnd && $0.id == cursorID
                                && $0.syncRecordID < cursorRecordID))
                }
            }
        } else if let start {
            if order == .forward {
                predicate = #Predicate {
                    $0.dataEpochID == nil && $0.endAt >= start
                        && ($0.endAt > cursorEnd
                            || ($0.endAt == cursorEnd && $0.id > cursorID)
                            || ($0.endAt == cursorEnd && $0.id == cursorID
                                && $0.syncRecordID > cursorRecordID))
                }
            } else {
                predicate = #Predicate {
                    $0.dataEpochID == nil && $0.endAt >= start
                        && ($0.endAt < cursorEnd
                            || ($0.endAt == cursorEnd && $0.id < cursorID)
                            || ($0.endAt == cursorEnd && $0.id == cursorID
                                && $0.syncRecordID < cursorRecordID))
                }
            }
        } else if end == nil {
            if order == .forward {
                predicate = #Predicate {
                    $0.dataEpochID == nil
                        && ($0.endAt > cursorEnd
                            || ($0.endAt == cursorEnd && $0.id > cursorID)
                            || ($0.endAt == cursorEnd && $0.id == cursorID
                                && $0.syncRecordID > cursorRecordID))
                }
            } else {
                predicate = #Predicate {
                    $0.dataEpochID == nil
                        && ($0.endAt < cursorEnd
                            || ($0.endAt == cursorEnd && $0.id < cursorID)
                            || ($0.endAt == cursorEnd && $0.id == cursorID
                                && $0.syncRecordID < cursorRecordID))
                }
            }
        } else {
            predicate = #Predicate { _ in false }
        }

        var descriptor = FetchDescriptor<StudySession>(
            predicate: predicate,
            sortBy: [
                SortDescriptor(\StudySession.endAt, order: order),
                SortDescriptor(\StudySession.id, order: order),
                SortDescriptor(\StudySession.syncRecordID, order: order)
            ]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    private struct SessionBatchResolution {
        var sessionsByID: [UUID: StudySession] = [:]
        var oversizedLogicalGroupIDs = Set<UUID>()

        mutating func merge(_ other: SessionBatchResolution) {
            sessionsByID.merge(other.sessionsByID) { _, newest in newest }
            oversizedLogicalGroupIDs.formUnion(
                other.oversizedLogicalGroupIDs
            )
        }
    }

    /// Exact-resolves a candidate set with one store scan in the ordinary
    /// case. `StudySession.id` is intentionally not unique because CloudKit
    /// replicas are retained, and the iOS 17 SwiftData schema has no supported
    /// compound-index declaration. Issuing one exact fetch per logical ID
    /// therefore turns a 256-row Home page into 256 lifetime table scans.
    ///
    /// The aggregate sentinel preserves the per-ID 256-copy trust boundary.
    /// If it fires, recursively splitting the finite ID set isolates only the
    /// oversized groups; valid neighbours remain available in lower-bound
    /// mode without ever accepting an arbitrary physical prefix.
    private static func resolvedSessionBatch(
        candidateIDs: Set<UUID>,
        epochID: UUID?,
        context: ModelContext,
        maximumIDsPerBatch: Int = 256
    ) throws -> SessionBatchResolution {
        let orderedIDs = candidateIDs.sorted()
        var result = SessionBatchResolution()
        for offset in stride(
            from: 0,
            to: orderedIDs.count,
            by: maximumIDsPerBatch
        ) {
            let end = min(offset + maximumIDsPerBatch, orderedIDs.count)
            result.merge(try resolvedSessionBatch(
                orderedCandidateIDs: Array(orderedIDs[offset..<end]),
                epochID: epochID,
                context: context
            ))
        }
        return result
    }

    private static func resolvedSessionBatch(
        orderedCandidateIDs: [UUID],
        epochID: UUID?,
        context: ModelContext
    ) throws -> SessionBatchResolution {
        try Task.checkCancellation()
        guard !orderedCandidateIDs.isEmpty else {
            return SessionBatchResolution()
        }

        let candidateIDs = orderedCandidateIDs
        let predicate: Predicate<StudySession>
        if let epochID {
            predicate = #Predicate {
                candidateIDs.contains($0.id) && $0.dataEpochID == epochID
            }
        } else {
            predicate = #Predicate {
                candidateIDs.contains($0.id) && $0.dataEpochID == nil
            }
        }
        let maximumAcceptedRows = NonnegativeIntPolicy.multiplying(
            candidateIDs.count,
            maximumPhysicalRowsPerLogicalSession,
            maximum: maximumRowsPerBatch
        )
        var descriptor = FetchDescriptor<StudySession>(predicate: predicate)
        descriptor.fetchLimit = NonnegativeIntPolicy.adding(
            maximumAcceptedRows,
            1
        )
        var rows = try context.fetch(descriptor)
        try Task.checkCancellation()

        if rows.count > maximumAcceptedRows {
            rows.removeAll()
            // A larger batch can hit the cap with valid groups. Admit no
            // partial group: split and re-read until both halves are exact.
            guard candidateIDs.count > 1 else {
                return SessionBatchResolution(
                    oversizedLogicalGroupIDs: Set(candidateIDs)
                )
            }
            let midpoint = candidateIDs.count / 2
            var result = try resolvedSessionBatch(
                orderedCandidateIDs: Array(candidateIDs[..<midpoint]),
                epochID: epochID,
                context: context
            )
            result.merge(try resolvedSessionBatch(
                orderedCandidateIDs: Array(candidateIDs[midpoint...]),
                epochID: epochID,
                context: context
            ))
            return result
        }

        let groups = Dictionary(grouping: rows, by: \.id)
        var result = SessionBatchResolution()
        result.sessionsByID.reserveCapacity(candidateIDs.count)
        for id in candidateIDs {
            let group = groups[id] ?? []
            guard group.count <= maximumPhysicalRowsPerLogicalSession else {
                result.oversizedLogicalGroupIDs.insert(id)
                continue
            }
            if let canonical = StudySessionSyncPolicy.canonicalSession(
                from: group
            ) {
                result.sessionsByID[id] = canonical
            }
        }
        return result
    }

    // Cache the SwiftData date before sorting. Only ties need further
    // comparisons of the underlying models.
    private static func presentedSessions<S: Collection>(
        _ sessions: S,
        start: Date?,
        end: Date?,
        order: SortOrder
    ) -> [StudySession] where S.Element == StudySession {
        var rows: [(session: StudySession, date: Date)] = []
        rows.reserveCapacity(sessions.count)
        for session in sessions {
            let date = session.endAt
            if let start, date < start { continue }
            if let end, date >= end { continue }
            rows.append((session, date))
        }
        rows.sort { lhs, rhs in
            if lhs.date == rhs.date { return isPresentedBefore(lhs.session, rhs.session, order: order) }
            return order == .forward ? lhs.date < rhs.date : lhs.date > rhs.date
        }
        return rows.map(\.session)
    }

    private static func isPresentedBefore(
        _ lhs: StudySession,
        _ rhs: StudySession,
        order: SortOrder
    ) -> Bool {
        if lhs.endAt != rhs.endAt {
            return order == .forward
                ? lhs.endAt < rhs.endAt
                : lhs.endAt > rhs.endAt
        }
        if lhs.id != rhs.id {
            return order == .forward
                ? lhs.id.uuidString < rhs.id.uuidString
                : lhs.id.uuidString > rhs.id.uuidString
        }
        return order == .forward
            ? lhs.syncRecordID.uuidString < rhs.syncRecordID.uuidString
            : lhs.syncRecordID.uuidString > rhs.syncRecordID.uuidString
    }

    private static func rawEdgeHasPassed(
        _ edge: StudySession,
        canonicalBoundary: StudySession,
        order: SortOrder
    ) -> Bool {
        !isPresentedBefore(edge, canonicalBoundary, order: order)
    }

    /// Returns a bounded page of active candidates. Callers must pass the page
    /// through `AchievementStonePolicy.resolvedVisibleCandidates` before use;
    /// that exact-ID lookup includes tombstones and prevents late stale rows
    /// from resurfacing without loading the lifetime ledger.
    static func achievementCandidateDescriptor(
        epochID: UUID?,
        start: Date? = nil,
        end: Date? = nil,
        order: SortOrder = .reverse,
        limit: Int
    ) -> FetchDescriptor<AchievementStone> {
        let predicate: Predicate<AchievementStone>
        switch (epochID, start, end) {
        case let (.some(epoch), .some(start), .some(end)):
            predicate = #Predicate {
                $0.dataEpochID == epoch
                    && $0.deletedAt == nil
                    && $0.achievedAt >= start
                    && $0.achievedAt < end
            }
        case let (.none, .some(start), .some(end)):
            predicate = #Predicate {
                $0.dataEpochID == nil
                    && $0.deletedAt == nil
                    && $0.achievedAt >= start
                    && $0.achievedAt < end
            }
        case let (.some(epoch), .none, .none):
            predicate = #Predicate { $0.dataEpochID == epoch && $0.deletedAt == nil }
        case (.none, .none, .none):
            predicate = #Predicate { $0.dataEpochID == nil && $0.deletedAt == nil }
        default:
            predicate = #Predicate { _ in false }
        }
        var descriptor = FetchDescriptor<AchievementStone>(
            predicate: predicate,
            sortBy: [SortDescriptor(\AchievementStone.achievedAt, order: order)]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    /// Includes tombstones so edit/delete/Undo can choose one mutation target
    /// without rewriting the other synchronized source replicas.
    static func achievementRevisionDescriptor(
        id: UUID,
        epochID: UUID?,
        limit: Int = AchievementStonePolicy.maximumPhysicalRowsPerLogicalStone + 1
    ) -> FetchDescriptor<AchievementStone> {
        let predicate: Predicate<AchievementStone>
        if let epochID {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == epochID }
        } else {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == nil }
        }
        // Always retain the canonical head inside this bounded mutation page.
        // Otherwise an unusually large duplicate set could let an arbitrary
        // fetch omit a newer tombstone and make an edit appear to resurrect it.
        var descriptor = FetchDescriptor<AchievementStone>(
            predicate: predicate,
            sortBy: [
                SortDescriptor(\AchievementStone.revision, order: .reverse),
                SortDescriptor(\AchievementStone.deletedAt, order: .reverse),
                SortDescriptor(\AchievementStone.deletionMutationID, order: .reverse),
                SortDescriptor(\AchievementStone.updatedAt, order: .reverse),
                SortDescriptor(\AchievementStone.createdAt, order: .reverse),
                SortDescriptor(\AchievementStone.achievedAt, order: .reverse),
                SortDescriptor(\AchievementStone.note, order: .reverse),
                SortDescriptor(\AchievementStone.subjectNameSnapshot, order: .reverse),
                SortDescriptor(\AchievementStone.syncRecordID, order: .reverse)
            ]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    static func rootAggregateDescriptor(
        epochID: UUID?,
        limit: Int
    ) -> FetchDescriptor<AggregatePebble> {
        let predicate: Predicate<AggregatePebble>
        if let epochID {
            predicate = #Predicate {
                $0.dataEpochID == epochID && $0.parentAggregateID == nil
            }
        } else {
            predicate = #Predicate {
                $0.dataEpochID == nil && $0.parentAggregateID == nil
            }
        }
        var descriptor = FetchDescriptor<AggregatePebble>(
            predicate: predicate,
            sortBy: [SortDescriptor(\AggregatePebble.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    static func aggregateDescriptor(
        id: UUID,
        epochID: UUID?,
        limit: Int = 4
    ) -> FetchDescriptor<AggregatePebble> {
        let predicate: Predicate<AggregatePebble>
        if let epochID {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == epochID }
        } else {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == nil }
        }
        var descriptor = FetchDescriptor<AggregatePebble>(
            predicate: predicate,
            sortBy: [SortDescriptor(\AggregatePebble.createdAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    static func legacyAggregateDescriptor(
        epochID: UUID?,
        limit: Int
    ) -> FetchDescriptor<Stratum> {
        let predicate: Predicate<Stratum>
        if let epochID {
            predicate = #Predicate { $0.dataEpochID == epochID }
        } else {
            predicate = #Predicate { $0.dataEpochID == nil }
        }
        var descriptor = FetchDescriptor<Stratum>(
            predicate: predicate,
            sortBy: [SortDescriptor(\Stratum.bakedAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }

    static func legacyAggregateDescriptor(
        id: UUID,
        epochID: UUID?,
        limit: Int = 4
    ) -> FetchDescriptor<Stratum> {
        let predicate: Predicate<Stratum>
        if let epochID {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == epochID }
        } else {
            predicate = #Predicate { $0.id == id && $0.dataEpochID == nil }
        }
        var descriptor = FetchDescriptor<Stratum>(
            predicate: predicate,
            sortBy: [SortDescriptor(\Stratum.bakedAt, order: .reverse)]
        )
        descriptor.fetchLimit = max(1, limit)
        return descriptor
    }
}

/// 記録's 「今週」 and 「今月」 are the calendar week and month that contain
/// today: the same 「今週」 the completion card and 積み上がり use, never a
/// rolling seven days.
enum LogPeriodPolicy {
    static func interval(
        for period: LogView.Period,
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) -> DateInterval? {
        switch period {
        case .week:
            WeeklyProgressPolicy.week(containing: now, calendar: calendar)
        case .month:
            calendar.dateInterval(of: .month, for: now)
        }
    }

    /// Every day of the period, including the days still to come, so the
    /// chart reads like a calendar rather than a window that slides.
    static func days(
        in interval: DateInterval,
        calendar: Calendar = .autoupdatingCurrent
    ) -> [Date] {
        var days: [Date] = []
        var day = calendar.startOfDay(for: interval.start)
        while day < interval.end, days.count < 32 {
            days.append(day)
            // The first instant after a midnight clock jump can be 01:00.
            // Keep each tick at its own day's start, including the next one.
            guard let next = calendar.dateInterval(of: .day, for: day)?.end, next > day else { break }
            day = next
        }
        return days
    }

    /// The days 「質量の推移」 labels: every day of a week; in a month the
    /// 1st, 8th, 15th and 22nd. Not `.stride(by: .weekOfMonth)`: Swift
    /// Charts stops the app on it (iOS 26.5: "BinningUnit+Calendar.swift:314:
    /// Component is not supported") as soon as 今月 has a bar to draw. Not
    /// the 29th either: its label starts too close to the end of the plot,
    /// and Charts cuts it to 「…」.
    static func axisDays(of days: [LogDailyMass], period: LogView.Period) -> [Date] {
        switch period {
        case .week:
            days.map(\.date)
        case .month:
            stride(from: 0, to: min(days.count, 28), by: 7).map { days[$0].date }
        }
    }

    /// 「9月21日(日)〜9月27日(土)」: says which days 「今週」 covers.
    static func rangeLabel(
        for interval: DateInterval,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        let lastDay = calendar.date(byAdding: .day, value: -1, to: interval.end)
            ?? interval.start
        var style = Date.FormatStyle.dateTime.month().day().weekday(.abbreviated)
        style.locale = calendar.locale ?? .autoupdatingCurrent
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        return String(
            localized: "\(interval.start.formatted(style))〜\(lastDay.formatted(style))",
            table: "Log",
            comment: "A range: its first and last day (e.g. 9月20日(日)〜9月26日(土)) or a record's start and end time (13:24〜13:49)"
        )
    }
}

/// The period tiles in 記録. Totals include every source; the split says how
/// much of it was self-reported and how much came from Screen Time, so the
/// measured part matches 「今週の実測」 in 積み上がり.
struct LogPeriodSummary: Equatable, Sendable {
    let totalSeconds: Int
    let grams: Int
    /// Timers that ran to their end (「完走した回数」).
    let timerCompletionCount: Int
    let selfReportedGrams: Int
    let screenTimeSeconds: Int

    /// The 「積んだ時間」 tile: credited focus time, read from the mass so it
    /// matches Wrapped and the card built from the same records.
    var focusMinutes: Int {
        DurationPresentation.focusMinutes(grams: grams)
    }

    init(records: [LogSessionRecord]) {
        totalSeconds = NonnegativeIntPolicy.sum(records.map(\.seconds))
        grams = NonnegativeIntPolicy.sum(records.map(\.grams))
        timerCompletionCount = records
            .filter { $0.source.isTimerCompletion }
            .count
        selfReportedGrams = NonnegativeIntPolicy.sum(
            records.filter { $0.source.isSelfReported }.map(\.grams)
        )
        screenTimeSeconds = NonnegativeIntPolicy.sum(
            records.filter { $0.source == .screenTime }.map(\.seconds)
        )
    }

    init(sessions: [StudySession]) {
        self.init(records: sessions.map(LogSessionRecord.init))
    }
}

/// When 記録 reloads. Three loads, each keyed by only what it depends on:
/// - the period page follows the 今週／今月 toggle, and is all a toggle reads;
/// - the newest thirty records, milestones and aggregate pebbles do not
///   depend on the period;
/// - the twelve month summaries change only with the month.
/// The period page, the newest thirty with the aggregates, and the months
/// are read off the main thread through AccumulationTimelineLoader
/// (LogHistoryReads.swift), one at a time (LogReadQueue); their cost grows
/// with lifetime history. Only the milestones stay on the main context: a
/// few dozen rows that an edit in this screen must refresh at once.
/// None reloads for an inactive flip (closing Control Center or the
/// notification shade); coming back from the background reloads all three.
enum LogHistoryLoadPolicy {
    enum Part: String, CaseIterable {
        /// The 今週／今月 page.
        case period
        /// The newest thirty records and the aggregate pebbles.
        case recent
        /// The twelve monthly jars.
        case months
    }

    @MainActor
    static func achievementRevisionRows(
        context: ModelContext,
        for id: UUID,
        epochID: UUID?
    ) throws -> [AchievementStone] {
        // A presented editor or an undo action can outlive the view that
        // opened it. Check the store again, even before @Query has refreshed.
        guard try ActivityResetStore.latestEpochID(context: context) == epochID else { return [] }
        let rows = try context.fetch(BoundedHistoryPolicy.achievementRevisionDescriptor(
            id: id,
            epochID: epochID
        ))
        guard rows.count <= AchievementStonePolicy.maximumPhysicalRowsPerLogicalStone else {
            throw AchievementMutationError.replicaSetOverflow
        }
        return rows
    }

    static func isVisible(_ scenePhase: ScenePhase) -> Bool {
        scenePhase != .background
    }

    /// After a 今週／今月 toggle the page on screen stays until the new one
    /// arrives, which on most phones is at once. Past this delay the
    /// placeholders take over, so the other period's figures never linger.
    static let periodReloadPlaceholderDelay: Duration = .milliseconds(250)

    /// The period page to draw, if any. Its figures and labels always
    /// describe one period: a page read for the other period lags the
    /// picker only until `reloadIsSlow`, and one read before a reset is
    /// never shown.
    static func shownPeriodContent(
        _ content: LogPeriodContent?,
        selected period: LogView.Period,
        currentEpochID: UUID?,
        reloadIsSlow: Bool
    ) -> LogPeriodContent? {
        guard let content, content.epochID == currentEpochID else { return nil }
        if content.period != period, reloadIsSlow { return nil }
        return content
    }

    /// The newest records and aggregates to draw, if any: never from
    /// before a reset.
    static func shownRecentContent(
        _ content: LogRecentContent?,
        currentEpochID: UUID?
    ) -> LogRecentContent? {
        guard let content, content.epochID == currentEpochID else { return nil }
        return content
    }

    /// The 結晶 archive to draw, if any: only one read under the
    /// verification that is current now. The newest records do not depend
    /// on verification and stay; the archive does, like every cache derived
    /// from aggregate projections (`AggregateProjectionCacheStamp`). After
    /// verified → pending → verified, an archive read before the pending
    /// phase stays hidden until a read under the new verification arrives,
    /// even if the reads in between were cancelled or failed.
    static func shownAggregateArchive(
        _ content: LogRecentContent?,
        currentEpochID: UUID?,
        projection: AggregateProjectionPresentationContext
    ) -> LogAggregateArchive? {
        guard let archive = shownRecentContent(content, currentEpochID: currentEpochID)?.aggregates,
              projection.acceptsVerifiedAggregateCache(archive.cacheStamp)
        else { return nil }
        return archive
    }

    /// The dates the range label names: those of the page on screen, which
    /// the tiles, chart and theme bar describe, even when today has moved
    /// into the next week or month while the new page is on its way. Only
    /// while no page is shown, the selected period around `now`.
    static func shownInterval(
        _ shown: LogPeriodContent?,
        selected period: LogView.Period,
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) -> DateInterval? {
        if let shown { return shown.interval }
        return LogPeriodPolicy.interval(for: period, now: now, calendar: calendar)
    }

    /// What stays after the period page failed to read: a page of this
    /// period and epoch (a refresh that failed); otherwise this period's
    /// name over no figures, never another period's or a pre-reset page.
    static func periodContentAfterFailedRead(
        _ content: LogPeriodContent?,
        period: LogView.Period,
        currentEpochID: UUID?,
        interval: DateInterval?,
        calendar: Calendar
    ) -> LogPeriodContent {
        if let content, content.period == period, content.epochID == currentEpochID {
            return content
        }
        return .empty(
            period: period,
            epochID: currentEpochID,
            interval: interval,
            calendar: calendar
        )
    }

    /// What stays after the newest records failed to read: this epoch's
    /// records (a refresh that failed); otherwise 最近の記録 says it could
    /// not read them. No content at all counts as nothing of this epoch,
    /// also when the epoch is nil (no reset ever), so the section always
    /// ends in a final state instead of loading forever.
    static func recentContentAfterFailedRead(
        _ content: LogRecentContent?,
        currentEpochID: UUID?
    ) -> LogRecentContent {
        if let content, content.epochID == currentEpochID { return content }
        return .unavailable(epochID: currentEpochID)
    }

    static func periodKey(
        epochID: UUID?,
        period: LogView.Period,
        scenePhase: ScenePhase,
        isCloudVerificationPending: Bool,
        now: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) -> String {
        let interval = LogPeriodPolicy.interval(for: period, now: now, calendar: calendar)
        let start = interval?.start.timeIntervalSinceReferenceDate ?? 0
        let end = interval?.end.timeIntervalSinceReferenceDate ?? 0
        return "\(epochID?.uuidString ?? "pre-reset")|\(period.rawValue)|\(isVisible(scenePhase))|\(isCloudVerificationPending)|\(start)|\(end)"
    }

    static func recentHistoryKey(
        epochID: UUID?,
        scenePhase: ScenePhase,
        isCloudVerificationPending: Bool
    ) -> String {
        "\(epochID?.uuidString ?? "pre-reset")|\(isVisible(scenePhase))|\(isCloudVerificationPending)"
    }

    static func monthSummaryKey(
        epochID: UUID?,
        scenePhase: ScenePhase,
        isCloudVerificationPending: Bool,
        now: Date = .now,
        calendar: Calendar = PomoGemCalendar.gregorian
    ) -> String {
        let month = calendar.dateInterval(of: .month, for: now)?.start
            .timeIntervalSinceReferenceDate ?? 0
        return "\(epochID?.uuidString ?? "pre-reset")|\(isVisible(scenePhase))|\(isCloudVerificationPending)|\(month)"
    }
}

struct LogView: View {
    enum Period: String, CaseIterable, Identifiable, Sendable {
        case week
        case month
        var id: Self { self }

        var title: String {
            switch self {
            case .week: String(localized: "今週", table: "Log", comment: "Log period picker: the calendar week that contains today")
            case .month: String(localized: "今月", table: "Log", comment: "Log period picker: the calendar month that contains today")
            }
        }
    }

    @Query private var activityResetMarkers: [ActivityResetMarker]
    @State private var period: Period = .week
    @State private var readQueue = LogReadQueue()

    init() {
        _activityResetMarkers = Query(BoundedHistoryPolicy.latestResetMarkerDescriptor())
    }

    var body: some View {
        let epochID = ActivityResetPolicy.currentEpochID(from: activityResetMarkers.map(\.policySnapshot))
        // Keep the picker and the serial reader across resets, but retire all
        // pages, presented sheets and undo state with the history they describe.
        LogEpochView(currentEpochID: epochID, period: $period, readQueue: readQueue)
            .id(epochID)
    }
}

private struct LogEpochView: View {
    typealias Period = LogView.Period
    let currentEpochID: UUID?
    @Binding private var period: Period
    private let readQueue: LogReadQueue

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isCloudOfflineSession) private var isCloudOfflineSession
    @Environment(\.aggregateProjectionPresentation)
    private var aggregateProjectionPresentation
    /// Live theme rows only; tombstones never count toward the row bound.
    @Query(sort: \Subject.sortOrder) private var storedSubjects: [Subject]
    /// Observed so a deletion delivered as a new physical row refreshes the
    /// list; see `SubjectSyncPolicy.presentationSubjects(live:tombstones:context:)`.
    @Query private var storedSubjectTombstones: [Subject]
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
#if DEBUG
    @Environment(AppRouter.self) private var router
#endif
    @State private var historyDate = Date.now
    @State private var selectedWrappedMonth: WrappedMonth?
    /// Nil until the first page arrives, so the first frames show
    /// placeholders instead of 「この期間の粒は、まだありません。」 over years
    /// of history that simply have not been read yet.
    @State private var periodContent: LogPeriodContent?
    /// The page for the chosen period is taking longer than
    /// `periodReloadPlaceholderDelay`.
    @State private var periodReloadIsSlow = false
    /// The same for 「一粒積むと、ここに記録が残ります。」 under 最近の記録.
    @State private var recentContent: LogRecentContent?
    @State private var achievementStones: [AchievementStone] = []
    @State private var monthSummaries: [LogMonthSummary] = []
    @State private var achievementPageIsPartial = false
    @State private var periodLoadFailed = false
    @State private var recentHistoryLoadFailed = false
    @State private var achievementLoadFailed = false
    /// The `recentHistoryKey` the milestones were last read for.
    @State private var achievementLoadKey: String?
    @State private var mutationError: String?
    @State private var selectedAchievement: AchievementEditSelection?
    @State private var selectedDay: HistoryDaySelection?
    @State private var showsPastHistory = false
    @State private var pendingAchievementUndo: AchievementStoneRevisionSnapshot?

    init(currentEpochID: UUID?, period: Binding<Period>, readQueue: LogReadQueue) {
        self.currentEpochID = currentEpochID
        _period = period
        self.readQueue = readQueue
        _storedSubjects = Query(SubjectSyncPolicy.liveRowsDescriptor(sortBy: [
            SortDescriptor(\Subject.sortOrder),
            SortDescriptor(\Subject.syncRecordID)
        ]))
        _storedSubjectTombstones = Query(SubjectSyncPolicy.tombstoneRowsDescriptor())
    }

    private var subjects: [Subject] {
        SubjectSyncPolicy.presentationSubjects(
            live: storedSubjects, tombstones: storedSubjectTombstones, context: modelContext
        )
    }

    /// Picking a period also forgets that the previous pick was slow, in the
    /// same update, so a new pick never opens on placeholders for a frame.
    private var periodSelection: Binding<Period> {
        Binding(
            get: { period },
            set: { newValue in
#if DEBUG
                if newValue != period {
                    // Before the change, so the audit is running when the
                    // new page's load starts.
                    router.logLoadAudit.begin(.period)
                }
#endif
                periodReloadIsSlow = false
                period = newValue
            }
        )
    }

    private var shownPeriodContent: LogPeriodContent? {
        LogHistoryLoadPolicy.shownPeriodContent(
            periodContent,
            selected: period,
            currentEpochID: currentEpochID,
            reloadIsSlow: periodReloadIsSlow
        )
    }

    /// The period the figures below the picker describe. Right after a
    /// toggle it is still the previous one, for as long as its page is shown.
    private var shownPeriod: Period {
        shownPeriodContent?.period ?? period
    }

    private var periodRecords: [LogSessionRecord] {
        shownPeriodContent?.records ?? []
    }

    private var periodPageIsPartial: Bool {
        shownPeriodContent?.isPartial ?? false
    }

    private var shownRecentContent: LogRecentContent? {
        LogHistoryLoadPolicy.shownRecentContent(
            recentContent,
            currentEpochID: currentEpochID
        )
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                Picker(
                    String(localized: "表示期間", table: "Log", comment: "Label of the 今週／今月 picker (read by VoiceOver)"),
                    selection: periodSelection
                ) {
                    ForEach(Period.allCases) { item in Text(item.title).tag(item) }
                }
                .pickerStyle(.segmented)

                if let interval = LogHistoryLoadPolicy.shownInterval(
                    shownPeriodContent,
                    selected: period
                ) {
                    Text(LogPeriodPolicy.rangeLabel(for: interval))
                        .font(.caption)
                        .foregroundStyle(PomoGemTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.bottom, 2)
                        .accessibilityLabel(String(
                            localized: "\(shownPeriod.title)、\(LogPeriodPolicy.rangeLabel(for: interval))",
                            table: "Log",
                            comment: "VoiceOver: two parts read together, e.g. a period and its date range, or a day and its spoken mass"
                        ))
                        .accessibilityIdentifier("log.period-range")
                }

                achievementUndoNotice

                if periodPageIsPartial {
                    Label(
                        String(
                            localized: "この期間は記録が多いため、最新\(BoundedHistoryPolicy.periodSessionLimit)件の表示分です。",
                            table: "Log",
                            comment: "Log: the period has more records than are read; the argument is how many of the newest are shown"
                        ),
                        systemImage: "rectangle.stack.badge.exclamationmark"
                    )
                    .font(.caption)
                    .foregroundStyle(PomoGemTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("log.partial-period-notice")
                }

                if let loadError {
                    Label(loadError, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(PomoGemTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                summaryGrid
                    .modifier(LoadingSummaryTiles(isLoading: shownPeriodContent == nil))
                // A chosen, real-world milestone is stronger evidence of
                // progress than charts or a random visual variant. Keep it
                // near the top of the log so a qualification or completed
                // deliverable is visible without hunting below rare stats.
                achievementArchive
                massChart
                subjectComposition
                if RareRewardReleasePolicy.isEnabled {
                    rarePebbles
                }
                wrappedArchive
                aggregateArchive
                recentHistory
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 30)
        }
        .background(NightBackground())
        .pomogemNavigationTitle(String(localized: "記録", table: "Log", comment: "Navigation title of the Log screen"))
        .toolbarTitleDisplayMode(.large)
        .fullScreenCover(item: $selectedWrappedMonth) { month in
            WrappedView(month: month)
                // Like the sheets below: a presentation does not inherit a
                // Dynamic Type size set above it, so without this the UI-test
                // AX5 launch showed Month in Review at the default size.
                .environment(\.dynamicTypeSize, dynamicTypeSize)
        }
        .sheet(item: $selectedDay) { day in
            DayHistorySheet(
                dayStart: day.dayStart,
                currentEpochID: currentEpochID,
                calendar: PomoGemCalendar.gregorian
            )
            .environment(\.dynamicTypeSize, dynamicTypeSize)
        }
        .sheet(isPresented: $showsPastHistory) {
            PastHistorySheet()
                .environment(\.dynamicTypeSize, dynamicTypeSize)
        }
        .sheet(item: $selectedAchievement, onDismiss: {
            selectedAchievement = nil
        }) { selection in
            AchievementEditorSheet(
                selection: selection,
                subjects: editableSubjects(for: selection),
                onSave: { draft in
                    saveAchievement(selection: selection, draft: draft)
                },
                onDelete: {
                    deleteAchievement(selection: selection)
                }
            )
            // Like the other sheets here: a sheet does not inherit a Dynamic
            // Type size set above it.
            .environment(\.dynamicTypeSize, dynamicTypeSize)
        }
        .alert(
            String(localized: "記念石を変更できません", table: "Log", comment: "Alert title: a milestone stone could not be changed"),
            isPresented: Binding(
                get: { mutationError != nil },
                set: { if !$0 { mutationError = nil } }
            )
        ) {
            Button(String(localized: "OK", table: "Log", comment: "Dismisses the milestone error alert"), role: .cancel) { mutationError = nil }
        } message: {
            Text(mutationError ?? String(localized: "もう一度お試しください。", table: "Log"))
        }
        .task(id: loadKey) {
            await loadPeriodPage(for: loadKey)
        }
        .task(id: period) {
            // Restarted by every toggle: the previous page stays for a
            // moment, then the placeholders take over if the new one is slow.
            try? await Task.sleep(for: LogHistoryLoadPolicy.periodReloadPlaceholderDelay)
            guard !Task.isCancelled else { return }
            periodReloadIsSlow = true
        }
        .task(id: recentHistoryKey) {
            await loadRecentHistory(for: recentHistoryKey)
        }
        .task(id: monthSummaryKey) {
            await loadMonthSummaries(for: monthSummaryKey)
        }
        // The screen can stay open over midnight. The load keys change
        // only for a new week or month. An open day stays on its selection.
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            historyDate = .now
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            historyDate = .now
        }
        .onChange(of: LogHistoryLoadPolicy.isVisible(scenePhase)) { _, isVisible in
            if isVisible {
                historyDate = .now
                return
            }
            // Coming back from the background reads the milestones again,
            // like everything else on this screen.
            achievementLoadKey = nil
#if DEBUG
            router.logLoadAudit.noteHidden()
#endif
        }
#if DEBUG
        .overlay(alignment: .topLeading) {
            if LocalPreviewLaunchPolicy.isUITestModeForCurrentProcess {
                LogLoadAuditProbe(audit: router.logLoadAudit)
            }
        }
#endif
    }

    /// Tells the UI-test load audit that a load has arrived (see LogLoadAudit).
    private func completeLoadAudit(_ part: LogHistoryLoadPolicy.Part) {
#if DEBUG
        router.logLoadAudit.complete(part)
#endif
    }

    private var summaryGrid: some View {
        let summary = shownPeriodContent?.presentation.summary
            ?? LogPeriodSummary(records: [])
        return VStack(alignment: .leading, spacing: 8) {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(spacing: 10) {
                        summaryTiles(summary)
                    }
                } else {
                    // One height for the three tiles: an English label such
                    // as "Completed sessions" wraps to two lines, and the
                    // tiles should still line up as one row.
                    HStack(spacing: 10) {
                        summaryTiles(summary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            summaryComposition(summary)
        }
    }

    @ViewBuilder
    private func summaryTiles(_ summary: LogPeriodSummary) -> some View {
        SummaryTile(
            label: periodPageIsPartial
                ? String(localized: "表示分の時間", table: "Log", comment: "Log tile: focus time of the records shown when the period is capped")
                : String(localized: "積んだ時間", table: "Log", comment: "Log tile: focus time added in the period"),
            value: formatMinutes(summary.focusMinutes),
            symbol: "hourglass",
            identifier: "log.summary.time"
        )
        // Timers that ran to their end; Screen Time chunks are not completions.
        SummaryTile(
            label: periodPageIsPartial
                ? String(localized: "表示分の完走", table: "Log", comment: "Log tile: completed timers among the records shown when the period is capped")
                : String(localized: "完走した回数", table: "Log", comment: "Log tile: timers that ran to their end"),
            value: "\(summary.timerCompletionCount)",
            symbol: "checkmark.circle",
            identifier: "log.summary.completions"
        )
        SummaryTile(
            label: periodPageIsPartial
                ? String(localized: "表示分の質量", table: "Log", comment: "Log tile: mass of the records shown when the period is capped")
                : (shownPeriod == .week
                    ? String(localized: "今週の質量", table: "Log", comment: "Log tile: mass added this calendar week")
                    : String(localized: "今月の質量", table: "Log", comment: "Log tile: mass added this calendar month")),
            value: formatMass(summary.grams),
            symbol: "scalemass",
            identifier: "log.summary.mass"
        )
    }

    /// Only shown when it applies, so a timer-only week stays uncluttered.
    @ViewBuilder
    private func summaryComposition(_ summary: LogPeriodSummary) -> some View {
        if summary.selfReportedGrams > 0 {
            Label(
                String(
                    localized: "このうち自己申告 \(formatMass(summary.selfReportedGrams))",
                    table: "Log",
                    comment: "Log: how much of the period's mass was self-reported; the argument is a mass such as 300g"
                ),
                systemImage: "hand.tap"
            )
            .font(.caption)
            .foregroundStyle(PomoGemTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("log.self-reported-share")
        }
        if summary.screenTimeSeconds > 0 {
            Label(
                String(
                    localized: "スクリーンタイムの\(DurationPresentation.minutesLabel(seconds: summary.screenTimeSeconds))は、完走した回数に含みません",
                    table: "Log",
                    comment: "Log: Screen Time learning in the period is not counted as completed timers; the argument is a duration"
                ),
                systemImage: "apps.iphone"
            )
            .font(.caption)
            .foregroundStyle(PomoGemTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("log.screen-time-share")
        }
    }

    private var massChart: some View {
        let values = shownPeriodContent?.presentation.dailyMass ?? []
        let descriptor = DailyMassChartDescriptor(
            values: values,
            period: shownPeriod,
            isPartial: periodPageIsPartial
        )
        return PomoGemCard {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    // 記録's cards have no kicker: the English ones were
                    // decoration, and in Japanese a kicker only repeated the
                    // title (「質量」 over 「質量の推移」).
                    Text("質量の推移", tableName: "Log", comment: "Log section title: the chart of mass per day")
                        .pomogemSectionTitle()
                }
                if shownPeriodContent == nil {
                    HistoryLoadingPlaceholder()
                } else if values.allSatisfy({ $0.grams == 0 }) {
                    EmptyChartMessage(text: String(localized: "この期間の粒は、まだありません。", table: "Log"))
                        .accessibilityChartDescriptor(descriptor)
                } else {
                    Chart(values) { item in
                        BarMark(
                            x: .value(String(localized: "日", table: "Log", comment: "Mass chart: name of the day axis"), item.date, unit: .day),
                            y: .value(String(localized: "グラム", table: "Log", comment: "Mass chart: name of the grams axis"), item.grams)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [PomoGemTheme.amber, PomoGemTheme.amber.opacity(0.44)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .cornerRadius(4)
                    }
                    .chartXAxis {
                        AxisMarks(values: LogPeriodPolicy.axisDays(of: values, period: shownPeriod)) { value in
                            AxisValueLabel(format: shownPeriod == .week ? .dateTime.weekday(.narrow) : .dateTime.day())
                            AxisGridLine().foregroundStyle(.clear)
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading) { value in
                            AxisGridLine().foregroundStyle(PomoGemTheme.glassEdge.opacity(0.08))
                            AxisValueLabel {
                                if let grams = value.as(Int.self) { Text(formatMass(grams)).font(.caption2) }
                            }
                        }
                    }
                    .frame(height: 180)
                    // The plot keeps a fixed height, so axis labels past
                    // AX1 overlapped one another ("4.0 kg" on "3.0 kg",
                    // "S MT WT F S"). VoiceOver reads the chart descriptor.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .chartOverlay { proxy in
                        GeometryReader { geometry in
                            Rectangle()
                                .fill(.clear)
                                .contentShape(Rectangle())
                                .onTapGesture { location in
                                    openDay(at: location, proxy: proxy, geometry: geometry, values: values)
                                }
                        }
                    }
                    .accessibilityChartDescriptor(descriptor)
                    .accessibilityIdentifier("log.mass-chart")
                    .accessibilityActions {
                        ForEach(values.filter { $0.grams > 0 }) { item in
                            Button(String(
                                localized: "\(DateText.monthDay(item.date))の記録を見る",
                                table: "Log",
                                comment: "VoiceOver action on the mass chart; the argument is a date such as 9月24日"
                            )) {
                                selectedDay = HistoryDaySelection(dayStart: item.date)
                            }
                        }
                    }
                    Text("棒を選ぶと、その日の記録を一件ずつ見られます。", tableName: "Log")
                        .font(.caption)
                        .foregroundStyle(PomoGemTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// A tap anywhere in a day's column opens that day, when it has records.
    private func openDay(
        at location: CGPoint,
        proxy: ChartProxy,
        geometry: GeometryProxy,
        values: [LogDailyMass]
    ) {
        guard let plotFrame = proxy.plotFrame else { return }
        let origin = geometry[plotFrame].origin
        guard let date = proxy.value(atX: location.x - origin.x, as: Date.self) else { return }
        let calendar = Calendar.autoupdatingCurrent
        guard let day = values.first(where: { calendar.isDate($0.date, inSameDayAs: date) }),
              day.grams > 0
        else { return }
        selectedDay = HistoryDaySelection(dayStart: day.date)
    }

    private var subjectComposition: some View {
        PomoGemCard {
            VStack(alignment: .leading, spacing: 17) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("取り組みの構成", tableName: "Log", comment: "Log section title: how the period's mass splits by theme")
                        .pomogemSectionTitle()
                }
                if shownPeriodContent == nil {
                    HistoryLoadingPlaceholder()
                } else if subjectMass.isEmpty {
                    EmptyChartMessage(text: String(localized: "積んだ取り組みがここに並びます。", table: "Log"))
                } else {
                    GeometryReader { proxy in
                        HStack(spacing: 3) {
                            ForEach(subjectMass) { item in
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color(hex: item.colorHex))
                                    .frame(width: max(4, proxy.size.width * item.fraction))
                                    .accessibilityLabel(String(
                                        localized: "\(displayedSubjectName(item))、\(NonnegativeIntPolicy.clamped(item.fraction * 100, maximum: 100))パーセント",
                                        table: "Log",
                                        comment: "VoiceOver: one theme's segment of the bar; theme name, then its share in percent"
                                    ))
                            }
                        }
                    }
                    .frame(height: 18)

                    VStack(spacing: 9) {
                        ForEach(subjectMass) { item in
                            HStack(spacing: 10) {
                                Circle().fill(Color(hex: item.colorHex)).frame(width: 9, height: 9)
                                Text(displayedSubjectName(item)).font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(formatMass(item.grams))
                                    .font(.system(.caption, design: .rounded, weight: .bold))
                                    .foregroundStyle(PomoGemTheme.muted)
                            }
                        }
                    }
                }
            }
        }
    }

    private func displayedSubjectName(_ item: LogSubjectMass) -> String {
        SubjectNamePolicy.localizedDisplayName(item.name, subjectID: UUID(uuidString: item.id))
    }

    private var rarePebbles: some View {
        let totals = RareRewardCounts.total(periodRecords.map(\.rareRewardCounts))
        let rareSessions = periodRecords.filter { $0.rareRewardCounts.rareCount > 0 }
        return PomoGemCard {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 14) {
                        RareStat(kind: .gold, count: totals.goldCount)
                        RareStat(kind: .prism, count: totals.prismCount)
                        if let latest = rareSessions.max(by: { $0.endAt < $1.endAt }) {
                            LabeledContent(
                                String(localized: "最後に出た日", table: "Log", comment: "Log: the date a rare gem last appeared in the period"),
                                value: latest.endAt.formatted(date: .abbreviated, time: .omitted)
                            )
                            .font(.caption)
                            .foregroundStyle(PomoGemTheme.muted)
                        }
                    }
                } else {
                    HStack(spacing: 18) {
                        RareStat(kind: .gold, count: totals.goldCount)
                        Divider().overlay(PomoGemTheme.glassEdge.opacity(0.15))
                        RareStat(kind: .prism, count: totals.prismCount)
                        Spacer()
                        if let latest = rareSessions.max(by: { $0.endAt < $1.endAt }) {
                            VStack(alignment: .trailing, spacing: 3) {
                                Text("最後に出た日", tableName: "Log", comment: "Log: the date a rare gem last appeared in the period").font(.caption2).foregroundStyle(PomoGemTheme.muted)
                                Text(latest.endAt.formatted(date: .abbreviated, time: .omitted))
                                    .font(.caption.weight(.bold))
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var achievementArchive: some View {
        let stones = uniqueAchievementStones
        if !stones.isEmpty {
            PomoGemCard {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("記念石アーカイブ", tableName: "Log", comment: "Log section title: the milestone stones")
                            .pomogemSectionTitle()
                        Text(achievementArchiveDescription(count: stones.count))
                            .font(.caption)
                            .foregroundStyle(PomoGemTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ForEach(stones) { stone in
                        Button {
                            selectedAchievement = AchievementEditSelection(stone)
                        } label: {
                            AchievementHistoryRow(stone: stone)
                        }
                        .buttonStyle(PomoGemBareButtonStyle())
                        .accessibilityIdentifier("achievement.history.row")
                        .accessibilityHint(Text("詳細を開いて、種類・取り組み・日付・メモを編集できます", tableName: "Log", comment: "VoiceOver hint on a milestone stone row"))
                        if stone.id != stones.last?.id {
                            Divider().overlay(PomoGemTheme.glassEdge.opacity(0.08))
                        }
                    }
                }
            }
        }
    }

    private var uniqueAchievementStones: [AchievementStone] {
        AchievementStonePolicy.canonicalStones(from: achievementStones)
        .filter { $0.deletedAt == nil }
        .sorted {
            if $0.achievedAt == $1.achievedAt { return $0.id.uuidString > $1.id.uuidString }
            return $0.achievedAt > $1.achievedAt
        }
    }

    @ViewBuilder
    private var achievementUndoNotice: some View {
        if let pendingAchievementUndo {
            PomoGemCard {
                HStack(spacing: 12) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.title3)
                        .foregroundStyle(PomoGemTheme.amber)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("記念石を削除しました", tableName: "Log")
                            .font(.subheadline.weight(.bold))
                        Text("質量は変わりません。記録・瓶・共有から非表示になりました。", tableName: "Log")
                            .font(.caption)
                            .foregroundStyle(PomoGemTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 4)
                    Button(String(localized: "元に戻す", table: "Log", comment: "Button: undo deleting a milestone stone")) {
                        undoAchievementDeletion(pendingAchievementUndo)
                    }
                    .font(.subheadline.weight(.bold))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .buttonStyle(PomoGemRowButtonStyle())
                    .accessibilityIdentifier("achievement.undo-delete")
                }
            }
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder
    private var wrappedArchive: some View {
        if !monthSummaries.isEmpty {
            PomoGemCard {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        // Not 「月ごとの瓶」: that is 積み上がり's 年月 shelf, a
                        // different view (history-11).
                        Text("月の振り返り", tableName: "Log", comment: "Log section title: the monthly Wrapped recaps")
                            .pomogemSectionTitle()
                        Text("直近12か月を、月ごとにふり返れます。", tableName: "Log")
                            .font(.caption)
                            .foregroundStyle(PomoGemTheme.muted)
                    }

                    ForEach(monthSummaries) { summary in
                        let month = summary.month
                        Button {
                            selectedWrappedMonth = month
                        } label: {
                            // The decorative icon steps aside when the row
                            // is too narrow, and at the largest sizes on an
                            // iPhone SE the chevron too, so a long month name
                            // such as "September 2026" wraps between words
                            // instead of breaking "Sep-".
                            ViewThatFits(in: .horizontal) {
                                monthRow(month: month, summary: summary, showsIcon: true)
                                monthRow(month: month, summary: summary, showsIcon: false)
                                monthRow(month: month, summary: summary, showsIcon: false, showsChevron: false)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PomoGemRowButtonStyle())
                    }

                    // The twelve months end here; older months are one step
                    // away instead of only at the bottom of 最近の記録.
                    Divider().overlay(PomoGemTheme.glassEdge.opacity(0.08))
                    Button {
                        showsPastHistory = true
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "calendar")
                                .foregroundStyle(PomoGemTheme.amber)
                                .frame(width: 28)
                                .accessibilityHidden(true)
                            Text("もっと前の月を見る", tableName: "Log", comment: "Log: row under the twelve monthly jars that opens 年月 for older months")
                                .font(.subheadline.weight(.bold))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(PomoGemTheme.muted)
                                .accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PomoGemRowButtonStyle())
                    .accessibilityHint(Text("年と月を選んで、日ごとの記録までたどれます", tableName: "Log"))
                    .accessibilityIdentifier(HistoryDrillDownAccessibilityID.pastHistoryFromMonths)
                }
            }
        }
    }

    private func monthRow(
        month: WrappedMonth,
        summary: LogMonthSummary,
        showsIcon: Bool,
        showsChevron: Bool = true
    ) -> some View {
        HStack(spacing: 12) {
            if showsIcon {
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .foregroundStyle(PomoGemTheme.amber)
                    .frame(width: 28)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(month.title)
                    .font(.subheadline.weight(.bold))
                Text(summary.rowLabel(formatMinutes: formatMinutes))
                    .font(.caption)
                    .foregroundStyle(PomoGemTheme.muted)
            }
            if showsChevron {
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(PomoGemTheme.muted)
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private var aggregateArchive: some View {
        let items = aggregateArchiveItems
        if aggregateProjectionPresentation.isCloudVerificationPending {
            PomoGemCard {
                Label(
                    isCloudOfflineSession
                        ? String(localized: "このiPhoneの結晶を確認中です。確認できた個別記録は引き続き表示しています。", table: "Log")
                        : String(localized: "iCloudの結晶を再集計中です。この端末で確認できた個別記録は引き続き表示しています。", table: "Log"),
                    systemImage: isCloudOfflineSession ? "checklist" : "icloud.and.arrow.down"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(PomoGemTheme.muted)
                .accessibilityIdentifier("log.aggregate-verification-pending")
            }
        } else if !items.isEmpty {
            PomoGemCard {
                LazyVStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("結晶アーカイブ", tableName: "Log", comment: "Log section title: the jar's crystals")
                            .pomogemSectionTitle()
                        Text("小さな粒は消えません。10粒ずつ結晶になり、瓶の中で動き続けます。", tableName: "Log")
                            .font(.caption)
                            .foregroundStyle(PomoGemTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if shownAggregateArchive?.isPartial == true {
                        Text(
                            "ここでは最新\(BoundedHistoryPolicy.aggregateRootLimit)個を表示しています。生涯の質量は、メニューの「積み上がりを見る」で確認できます。",
                            tableName: "Log",
                            comment: "Crystal archive note; the argument is how many crystals are listed"
                        )
                            .font(.caption)
                            .foregroundStyle(PomoGemTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 16) {
                            AggregateArchiveRow(item: item)
                            if item.id != items.last?.id {
                                Divider().overlay(PomoGemTheme.glassEdge.opacity(0.08))
                            }
                        }
                    }
                }
            }
        }
    }

    private var aggregateArchiveItems: [LogAggregateArchiveItem] {
        guard let archive = shownAggregateArchive else { return [] }
        return archive.items(period: periodRecords, recent: shownRecentContent?.records ?? [])
    }

    private var shownAggregateArchive: LogAggregateArchive? {
        LogHistoryLoadPolicy.shownAggregateArchive(
            recentContent,
            currentEpochID: currentEpochID,
            projection: aggregateProjectionPresentation
        )
    }

    private var recentHistory: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                // The trait sits on the title alone, so 「最新30件」 stays its
                // own element.
                Text("最近の記録", tableName: "Log", comment: "Log section title: the newest records").pomogemSectionTitle()
                Spacer()
                Text("最新30件", tableName: "Log", comment: "Beside 最近の記録: the list holds the newest thirty records").font(.caption).foregroundStyle(PomoGemTheme.muted)
            }
            if let recent = shownRecentContent {
                if recent.isUnavailable {
                    // Not 「一粒積むと…」: the records may be years deep.
                    PomoGemCard {
                        EmptyChartMessage(text: String(
                            localized: "最近の記録を読み込めませんでした。",
                            table: "Log",
                            comment: "Log: shown under 最近の記録 when the newest records could not be read"
                        ))
                        .accessibilityIdentifier("log.recent.unavailable")
                    }
                } else if recent.records.isEmpty {
                    PomoGemCard { EmptyChartMessage(text: String(localized: "一粒積むと、ここに記録が残ります。", table: "Log")) }
                } else {
                    recentRows(Array(recent.records.prefix(BoundedHistoryPolicy.recentSessionLimit)))
                }
            } else {
                PomoGemCard { HistoryLoadingPlaceholder() }
            }
        }
    }

    @ViewBuilder
    private func recentRows(_ records: [LogSessionRecord]) -> some View {
        VStack(spacing: 0) {
            ForEach(records) { record in
                HistorySessionRow(item: record.row)
                if record.id != records.last?.id {
                    Divider().overlay(PomoGemTheme.glassEdge.opacity(0.08)).padding(.leading, 48)
                }
            }
        }
        .background(PomoGemTheme.card, in: RoundedRectangle(cornerRadius: 16))

        // The list stays bounded; older history is one step away,
        // by year, month and day.
        Button {
            showsPastHistory = true
        } label: {
            Label(
                String(localized: "過去の記録を月・日ごとに見る", table: "Log", comment: "Log: opens 年月 to reach older history by month and day"),
                systemImage: "calendar"
            )
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(PomoGemSecondaryButtonStyle())
        .accessibilityHint(Text("年と月を選んで、日ごとの記録までたどれます", tableName: "Log"))
        .accessibilityIdentifier(HistoryDrillDownAccessibilityID.pastHistory)
    }

    private var subjectMass: [LogSubjectMass] {
        shownPeriodContent?.presentation.subjectMass ?? []
    }

    private var loadKey: String {
        LogHistoryLoadPolicy.periodKey(
            epochID: currentEpochID,
            period: period,
            scenePhase: scenePhase,
            isCloudVerificationPending: aggregateProjectionPresentation.isCloudVerificationPending,
            now: historyDate
        )
    }

    private var recentHistoryKey: String {
        LogHistoryLoadPolicy.recentHistoryKey(
            epochID: currentEpochID,
            scenePhase: scenePhase,
            isCloudVerificationPending: aggregateProjectionPresentation.isCloudVerificationPending
        )
    }

    private var loadError: String? {
        guard periodLoadFailed || recentHistoryLoadFailed || achievementLoadFailed else { return nil }
        return String(localized: "記録の一部を読み込めませんでした。もう一度この画面を開いてください。", table: "Log")
    }

    private var monthSummaryKey: String {
        LogHistoryLoadPolicy.monthSummaryKey(
            epochID: currentEpochID,
            scenePhase: scenePhase,
            isCloudVerificationPending: aggregateProjectionPresentation.isCloudVerificationPending,
            now: historyDate
        )
    }

    /// The 今週／今月 page: the only read a toggle causes. Bounded, and read
    /// off the main thread through AccumulationTimelineLoader, so 記録 keeps
    /// scrolling and answering while it arrives.
    @MainActor
    private func loadPeriodPage(for key: String) async {
        guard LogHistoryLoadPolicy.isVisible(scenePhase) else { return }
        loadAchievementsBeforeLifetimeReads()
        let epochID = currentEpochID
        let period = self.period
        let calendar = Calendar.autoupdatingCurrent
        let interval = LogPeriodPolicy.interval(
            for: period,
            now: historyDate,
            calendar: calendar
        )
        do {
            let container = modelContext.container
            let content = try await readQueue.run(first: true) {
#if DEBUG && targetEnvironment(simulator)
                try await LogReadFaultInjection.beforeRead(.period)
#endif
                return try await AccumulationTimelineLoader.read(from: container) { repository in
                    try await repository.logPeriodContent(
                        period: period,
                        interval: interval,
                        calendar: calendar,
                        currentEpochID: epochID
                    )
                }
            }
            try Task.checkCancellation()
            guard key == loadKey else { return }
            periodContent = content
            periodLoadFailed = false
        } catch is CancellationError {
            return
        } catch {
            guard key == loadKey else { return }
            periodLoadFailed = true
            periodContent = LogHistoryLoadPolicy.periodContentAfterFailedRead(
                periodContent,
                period: period,
                currentEpochID: epochID,
                interval: interval,
                calendar: calendar
            )
        }
        completeLoadAudit(.period)
    }

    /// The newest thirty records and the aggregate pebbles: they do not
    /// depend on 今週／今月, so a toggle never re-reads them. Off the main
    /// thread, like the period page.
    @MainActor
    private func loadRecentHistory(for key: String) async {
        guard LogHistoryLoadPolicy.isVisible(scenePhase) else { return }
        loadAchievementsBeforeLifetimeReads()
        let epochID = currentEpochID
        // Nil while iCloud verification is pending: the aggregates are then
        // not read, and whatever is read is tied to this verification.
        let aggregateCacheStamp = aggregateProjectionPresentation.verifiedCacheStamp
        do {
            let container = modelContext.container
            let content = try await readQueue.run {
#if DEBUG && targetEnvironment(simulator)
                try await LogReadFaultInjection.beforeRead(.recent)
#endif
                return try await AccumulationTimelineLoader.read(from: container) { repository in
                    try await repository.logRecentContent(
                        currentEpochID: epochID,
                        aggregateCacheStamp: aggregateCacheStamp
                    )
                }
            }
            try Task.checkCancellation()
            guard key == recentHistoryKey else { return }
            recentContent = content
            recentHistoryLoadFailed = false
        } catch is CancellationError {
            return
        } catch {
            guard key == recentHistoryKey else { return }
            recentHistoryLoadFailed = true
            recentContent = LogHistoryLoadPolicy.recentContentAfterFailedRead(
                recentContent,
                currentEpochID: epochID
            )
        }
        completeLoadAudit(.recent)
    }

    /// Reads the milestones once per `recentHistoryKey`, before any of that
    /// key's reads starts off the main thread. Each load calls it first, so
    /// whichever runs first reads them while the store is idle.
    ///
    /// The contexts of one container take turns at the store (Core Data runs
    /// every request for a store on one serial SQL queue): a main-context
    /// fetch that arrives while a lifetime-sized read is running off the
    /// main thread waits for it, and the screen freezes just as if the main
    /// thread ran that read.
    @MainActor
    private func loadAchievementsBeforeLifetimeReads() {
#if DEBUG
        // The first load after a return from the background starts the
        // UI-test audit of that return, and every load marks when reading
        // starts, both before anything is read.
        router.logLoadAudit.beginResumeIfReturning()
        router.logLoadAudit.loadStarting()
#endif
        let key = recentHistoryKey
        guard achievementLoadKey != key else { return }
        achievementLoadKey = key
        loadAchievements()
    }

    /// Milestones stay on the main context: at most `achievementLimit`
    /// candidates from a table that holds only milestones, and an edit,
    /// deletion or undo in this screen re-reads them before the sheet closes.
    @MainActor
    private func loadAchievements() {
        guard LogHistoryLoadPolicy.isVisible(scenePhase) else { return }
#if DEBUG
        let startedAt = ProcessInfo.processInfo.systemUptime
        defer {
            router.logLoadAudit.noteMilestoneRead(
                seconds: ProcessInfo.processInfo.systemUptime - startedAt
            )
        }
#endif
        let epochID = currentEpochID
        do {
            let achievementRaw = try modelContext.fetch(BoundedHistoryPolicy.achievementCandidateDescriptor(
                epochID: epochID,
                order: .reverse,
                limit: BoundedHistoryPolicy.achievementLimit + 1
            ))
            achievementPageIsPartial = achievementRaw.count > BoundedHistoryPolicy.achievementLimit
            achievementStones = try AchievementStonePolicy.resolvedVisibleCandidates(
                from: Array(achievementRaw.prefix(BoundedHistoryPolicy.achievementLimit)),
                context: modelContext
            )
            achievementLoadFailed = false
        } catch {
            achievementLoadFailed = true
        }
    }

    /// Reads through AccumulationTimelineLoader, off the main thread. On an
    /// error the section stays hidden, as it does for a person with no history.
    @MainActor
    private func loadMonthSummaries(for key: String) async {
        guard LogHistoryLoadPolicy.isVisible(scenePhase) else { return }
        loadAchievementsBeforeLifetimeReads()
        let epochID = currentEpochID
        // Gregorian like the month titles, 年月, Wrapped and the card, so a
        // row opens the same month it is labelled with on any calendar.
        let calendar = PomoGemCalendar.gregorian
        let now = historyDate
        do {
            let container = modelContext.container
            let summaries = try await readQueue.run {
#if DEBUG && targetEnvironment(simulator)
                try await LogReadFaultInjection.beforeRead(.months)
#endif
                return try await AccumulationTimelineLoader.read(from: container) { repository in
                    try await repository.recentMonthSummaries(
                        endingAt: now,
                        currentEpochID: epochID,
                        calendar: calendar
                    )
                }
            }
            try Task.checkCancellation()
            guard key == monthSummaryKey else { return }
            monthSummaries = summaries.map {
                LogMonthSummary(
                    month: WrappedMonth(containing: $0.monthStart, calendar: calendar),
                    // Credited time from the month's mass, like the tiles
                    // above and Wrapped (see DurationPresentation).
                    minutes: DurationPresentation.focusMinutes(grams: $0.grams),
                    pebbleCount: $0.sessionCount
                )
            }
            completeLoadAudit(.months)
        } catch is CancellationError {
            return
        } catch {
            guard key == monthSummaryKey else { return }
            monthSummaries = []
            completeLoadAudit(.months)
        }
    }

    private func editableSubjects(
        for selection: AchievementEditSelection
    ) -> [Subject] {
        SubjectSyncPolicy.canonicalSubjects(from: subjects)
        .filter { !$0.isArchived || $0.id == selection.subjectID }
        .sorted { lhs, rhs in
            if lhs.sortOrder == rhs.sortOrder { return lhs.id.uuidString < rhs.id.uuidString }
            return lhs.sortOrder < rhs.sortOrder
        }
    }

    @MainActor
    private func saveAchievement(
        selection: AchievementEditSelection,
        draft: AchievementEditDraft
    ) -> String? {
        do {
            let values = try LogHistoryLoadPolicy.achievementRevisionRows(
                context: modelContext, for: selection.id, epochID: selection.dataEpochID
            )
            guard let canonical = AchievementStonePolicy.canonicalStone(from: values),
                  canonical.deletedAt == nil else {
                loadAchievements()
                return String(localized: "この記念石は別の端末ですでに削除されています。", table: "Log")
            }
            let result: AchievementStoneRevisionPolicy.MutationResult
            if let subjectID = draft.subjectID {
                guard let subject = subjects.first(where: { $0.id == subjectID }) else {
                    return String(localized: "選んだ取り組みが見つかりません。取り組みを選び直してください。", table: "Log")
                }
                result = AchievementStoneRevisionPolicy.edit(
                    values,
                    subject: subject,
                    kind: draft.kind,
                    note: draft.note,
                    achievedAt: draft.achievedAt
                )
            } else {
                // The stone's own theme is not offered (deleted in Settings).
                // Keep it exactly as it is rather than relabelling the stone.
                result = AchievementStoneRevisionPolicy.editKeepingSubject(
                    values,
                    kind: draft.kind,
                    note: draft.note,
                    achievedAt: draft.achievedAt
                )
            }
            guard result == .applied else {
                return String(localized: "この記念石の編集履歴が上限に達したため、編集できませんでした。", table: "Log")
            }
            try modelContext.save()
            loadAchievements()
            return nil
        } catch {
            modelContext.rollback()
            loadAchievements()
            return String(localized: "編集内容を保存できませんでした。通信状態を確認して、もう一度お試しください。", table: "Log")
        }
    }

    @MainActor
    private func deleteAchievement(
        selection: AchievementEditSelection
    ) -> String? {
        do {
            let values = try LogHistoryLoadPolicy.achievementRevisionRows(
                context: modelContext, for: selection.id, epochID: selection.dataEpochID
            )
            guard let canonical = AchievementStonePolicy.canonicalStone(from: values) else {
                return String(localized: "この記念石は見つかりませんでした。", table: "Log")
            }
            guard canonical.deletedAt == nil else {
                loadAchievements()
                return String(localized: "この記念石は別の端末ですでに削除されています。", table: "Log")
            }
            let snapshot = AchievementStoneRevisionSnapshot(canonical)
            guard AchievementStoneRevisionPolicy.delete(values) == .applied else {
                return String(localized: "この記念石の編集履歴が上限に達したため、削除できませんでした。", table: "Log")
            }
            try modelContext.save()
            pendingAchievementUndo = snapshot
            loadAchievements()
            return nil
        } catch {
            modelContext.rollback()
            loadAchievements()
            return String(localized: "記念石を削除できませんでした。通信状態を確認して、もう一度お試しください。", table: "Log")
        }
    }

    @MainActor
    private func undoAchievementDeletion(
        _ snapshot: AchievementStoneRevisionSnapshot
    ) {
        do {
            let values = try LogHistoryLoadPolicy.achievementRevisionRows(
                context: modelContext,
                for: snapshot.id,
                epochID: snapshot.dataEpochID
            )
            guard let canonical = AchievementStonePolicy.canonicalStone(from: values) else {
                mutationError = String(localized: "削除した記念石が見つからないため、元に戻せませんでした。", table: "Log")
                return
            }
            if canonical.deletedAt == nil {
                pendingAchievementUndo = nil
                loadAchievements()
                return
            }
            let subject = snapshot.subjectID.flatMap { subjectID in
                subjects.first { $0.id == subjectID }
            }
            guard AchievementStoneRevisionPolicy.restore(
                values,
                snapshot: snapshot,
                subject: subject
            ) == .applied else {
                mutationError = String(localized: "この記念石の編集履歴が上限に達したため、元に戻せませんでした。", table: "Log")
                return
            }
            try modelContext.save()
            pendingAchievementUndo = nil
            loadAchievements()
        } catch {
            modelContext.rollback()
            loadAchievements()
            mutationError = String(localized: "削除した記念石を元に戻せませんでした。通信状態を確認して、もう一度お試しください。", table: "Log")
        }
    }

    private func achievementArchiveDescription(count: Int) -> String {
        if achievementPageIsPartial {
            return String(
                localized: "瓶では新しい12個が動き、ここでは最新\(count)個を表示しています。行をタップすると編集・削除できます。",
                table: "Log",
                comment: "Milestone archive caption when the list is capped; the argument is how many stones are listed"
            )
        }
        return String(
            localized: "瓶では新しい12個が動き、これまでの\(count)個を振り返れます。行をタップすると編集・削除できます。",
            table: "Log",
            comment: "Milestone archive caption; the argument is how many stones there are"
        )
    }

    private func formatMass(_ grams: Int) -> String {
        grams >= 1_000
            ? MassText.kilograms(fromGrams: grams, fractionDigits: 1)
            : MassText.grams(value: grams)
    }

    private func formatMinutes(_ minutes: Int) -> String {
        DurationPresentation.minutesLabel(minutes)
    }
}

private enum AchievementMutationError: Error {
    case replicaSetOverflow
}

private struct LogMonthSummary: Identifiable {
    let month: WrappedMonth
    let minutes: Int
    let pebbleCount: Int

    var id: Date { month.id }

    func rowLabel(formatMinutes: (Int) -> String) -> String {
        ListText.compact([formatMinutes(minutes), CountText.gems(pebbleCount)])
    }
}

private struct DailyMassChartDescriptor: AXChartDescriptorRepresentable {
    let values: [LogDailyMass]
    let period: LogView.Period
    let isPartial: Bool

    /// Whole sentences, each its own format string, joined the way the
    /// language joins sentences (SentenceText). Grams are read as words
    /// (MassText.spoken): 「250グラム」, "250 grams".
    var accessibilitySummary: String {
        let safeValues = values.map { max(0, $0.grams) }
        let total = NonnegativeIntPolicy.sum(safeValues)
        guard !values.isEmpty else {
            return SentenceText.join([
                titleSentence,
                String(localized: "日ごとのデータはありません。", table: "Log", comment: "VoiceOver chart summary: the period has no days"),
                totalSentence(grams: 0)
            ])
        }
        guard let maximum = safeValues.max(), maximum > 0,
              let maximumIndex = safeValues.firstIndex(of: maximum)
        else {
            return SentenceText.join([
                titleSentence,
                daysAndTotalSentence(days: values.count, grams: 0),
                String(localized: "記録された質量はありません。", table: "Log", comment: "VoiceOver chart summary: no mass in the period")
            ])
        }
        let maximumDate = spokenDate(values[maximumIndex].date)
        return SentenceText.join([
            titleSentence,
            daysAndTotalSentence(days: values.count, grams: total),
            String(
                localized: "最大は\(maximumDate)の\(MassText.spoken(grams: maximum))。",
                table: "Log",
                comment: "VoiceOver chart summary: the day with the most mass; the arguments are a spoken date and a spoken mass"
            )
        ])
    }

    private var titleSentence: String {
        switch period {
        case .week:
            String(localized: "今週の質量の推移。", table: "Log", comment: "VoiceOver chart summary, first sentence: this week's mass chart")
        case .month:
            String(localized: "今月の質量の推移。", table: "Log", comment: "VoiceOver chart summary, first sentence: this month's mass chart")
        }
    }

    private func totalSentence(grams: Int) -> String {
        let mass = MassText.spoken(grams: grams)
        return isPartial
            ? String(localized: "最新記録の表示分合計\(mass)。", table: "Log", comment: "VoiceOver chart summary: total of the records shown when the period is capped; the argument is a spoken mass")
            : String(localized: "期間合計\(mass)。", table: "Log", comment: "VoiceOver chart summary: the period's total; the argument is a spoken mass")
    }

    private func daysAndTotalSentence(days: Int, grams: Int) -> String {
        let mass = MassText.spoken(grams: grams)
        return isPartial
            ? String(localized: "\(days)日分、最新記録の表示分合計\(mass)。", table: "Log", comment: "VoiceOver chart summary: number of days, then the total of the records shown when the period is capped (a spoken mass)")
            : String(localized: "\(days)日分、期間合計\(mass)。", table: "Log", comment: "VoiceOver chart summary: number of days, then the period's total (a spoken mass)")
    }

    func makeChartDescriptor() -> AXChartDescriptor {
        let categories = values.map { spokenDate($0.date) }
        let maximum = values.map { max(0, $0.grams) }.max() ?? 0
        let upperBound = Double(max(1, maximum))
        let xAxis = AXCategoricalDataAxisDescriptor(
            title: String(localized: "日付", table: "Log", comment: "VoiceOver: name of the mass chart's date axis"),
            categoryOrder: categories
        )
        let yAxis = AXNumericDataAxisDescriptor(
            title: String(localized: "質量", table: "Log", comment: "Day summary tile: total mass"),
            range: 0 ... upperBound,
            gridlinePositions: maximum > 0 ? [0, upperBound] : [0]
        ) { value in
            MassText.spoken(grams: NonnegativeIntPolicy.clamped(value.rounded()))
        }
        let points = values.map { item in
            let date = spokenDate(item.date)
            let grams = max(0, item.grams)
            return AXDataPoint(
                x: date,
                y: Double(grams),
                label: String(
                    localized: "\(date)、\(MassText.spoken(grams: grams))",
                    table: "Log",
                    comment: "VoiceOver: two parts read together, e.g. a period and its date range, or a day and its spoken mass"
                )
            )
        }
        let series = AXDataSeriesDescriptor(
            name: String(localized: "日ごとの質量", table: "Log", comment: "VoiceOver: name of the mass chart's data series"),
            isContinuous: false,
            dataPoints: points
        )
        return AXChartDescriptor(
            title: String(localized: "質量の推移", table: "Log", comment: "Log section title: the chart of mass per day"),
            summary: accessibilitySummary,
            xAxis: xAxis,
            yAxis: yAxis,
            series: [series]
        )
    }

    private func spokenDate(_ date: Date) -> String {
        date.formatted(.dateTime.month(.wide).day().weekday(.wide).locale(PomoGemLocale.current))
    }
}

/// One row of 「結晶アーカイブ」. Roots are built on the repository's
/// actor; legacy layers here, with the records on screen that they hold.
struct LogAggregateArchiveItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let createdAt: Date
    let level: Int
    let pebbleCount: Int
    let grams: Int
    let measuredPebbleCount: Int
    let manualPebbleCount: Int
    let goldPebbleCount: Int
    let prismPebbleCount: Int
    let colorMix: [StratumColorFraction]
    let subjectMix: [AggregateSubjectFraction]
    let periodStart: Date
    let periodEnd: Date

    init(aggregate: AggregatePebble) {
        id = aggregate.id
        createdAt = aggregate.createdAt
        level = aggregate.level
        pebbleCount = aggregate.pebbleCount
        grams = aggregate.grams
        measuredPebbleCount = aggregate.measuredPebbleCount
        manualPebbleCount = aggregate.manualPebbleCount
        goldPebbleCount = aggregate.goldPebbleCount
        prismPebbleCount = aggregate.prismPebbleCount
        colorMix = aggregate.colorMix
        subjectMix = aggregate.subjectMix
        periodStart = aggregate.periodStart
        periodEnd = aggregate.periodEnd
    }

    init(legacy layer: LogLegacyLayer, members: [LogSessionRecord]) {
        id = layer.id
        createdAt = layer.bakedAt
        level = StrataMath.decimalAggregateLevel(forPebbleCount: layer.pebbleCount)
        pebbleCount = layer.pebbleCount
        grams = layer.grams
        manualPebbleCount = members.lazy.filter { !$0.source.isMeasured }.count
        measuredPebbleCount = members.isEmpty ? layer.pebbleCount : members.count - manualPebbleCount
        let rewards = RareRewardCounts.total(members.map(\.rareRewardCounts))
        goldPebbleCount = rewards.goldCount
        prismPebbleCount = rewards.prismCount
        colorMix = layer.colorMix
        subjectMix = StrataMath.mergedSubjectMix(
            members.map {
                [AggregateSubjectFraction(
                    name: $0.displaySubjectName,
                    subjectID: $0.row.subjectID,
                    colorHex: $0.displaySubjectColorHex,
                    pebbleCount: 1
                )]
            }
        )
        periodStart = members.lazy.map(\.startAt).min() ?? layer.bakedAt
        periodEnd = members.lazy.map(\.endAt).max() ?? layer.bakedAt
    }

    var periodLabel: String {
        let calendar = Calendar.autoupdatingCurrent
        let start = Self.unbreakable(periodStart.formatted(.dateTime.year().month().day()))
        guard !calendar.isDate(periodStart, inSameDayAs: periodEnd) else { return start }
        return "\(start) – \(Self.unbreakable(periodEnd.formatted(.dateTime.year().month().day())))"
    }

    /// Keeps one date on one line: English dates have spaces ("Sep 27,
    /// 2026"), and a narrow row broke them as 「Sep 27, 2026 – Sep」 over
    /// 「28, 2026」. Now the row can only break between the two dates.
    /// Japanese dates (2026/9/27) have no spaces, so nothing changes there.
    private static func unbreakable(_ date: String) -> String {
        date.replacingOccurrences(of: " ", with: "\u{00A0}")
    }

    var formattedMass: String {
        grams >= 1_000
            ? MassText.kilograms(fromGrams: grams, fractionDigits: 1)
            : MassText.grams(value: grams)
    }
}

private struct AggregateArchiveRow: View {
    let item: LogAggregateArchiveItem

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if dynamicTypeSize.isAccessibilitySize {
                // One piece per line: beside the swatch and the mass, the
                // title and the dates were squeezed a word per line.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 13) {
                        AggregateArchiveSwatch(item: item)
                        title
                    }
                    period
                    mass
                    origin
                }
            } else {
                HStack(alignment: .center, spacing: 13) {
                    AggregateArchiveSwatch(item: item)

                    VStack(alignment: .leading, spacing: 3) {
                        title
                        period
                    }

                    Spacer(minLength: 6)

                    VStack(alignment: .trailing, spacing: 2) {
                        mass
                        origin
                    }
                }
            }

            AggregateColorBar(mix: item.colorMix)

            if !item.subjectMix.isEmpty {
                VStack(spacing: 5) {
                    ForEach(Array(item.subjectMix.prefix(3).enumerated()), id: \.offset) { _, subject in
                        HStack(spacing: 7) {
                            Circle()
                                .fill(Color(hex: subject.colorHex))
                                .frame(width: 7, height: 7)
                            Text(subject.displayName)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                            Spacer()
                            Text(CountText.gems(subject.pebbleCount))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(PomoGemTheme.muted)
                        }
                    }
                    if item.subjectMix.count > 3 {
                        Text("ほか \(item.subjectMix.count - 3)件", tableName: "Log", comment: "Crystal archive row: how many more themes the crystal holds beyond the three listed")
                            .font(.caption2)
                            .foregroundStyle(PomoGemTheme.muted)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 7) { compositionBadges }
                VStack(alignment: .leading, spacing: 7) { compositionBadges }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityDescription)
    }

    private var title: some View {
        Text("×\(item.pebbleCount) の結晶", tableName: "Log", comment: "Crystal archive row title; the argument is how many gems it holds")
            .font(.system(.headline, design: .rounded, weight: .heavy))
    }

    private var period: some View {
        Text(item.periodLabel)
            .font(.caption2)
            .foregroundStyle(PomoGemTheme.muted)
    }

    private var mass: some View {
        Text(item.formattedMass)
            .font(.system(.subheadline, design: .rounded, weight: .heavy))
    }

    private var origin: some View {
        Text("元 \(item.pebbleCount)粒", tableName: "Log", comment: "Crystal archive row: how many gems the crystal was made from")
            .font(.caption2)
            .foregroundStyle(PomoGemTheme.muted)
    }

    private var accessibilityDescription: String {
        guard RareRewardReleasePolicy.isEnabled else {
            return String(
                localized: "\(CountText.gems(item.pebbleCount))の結晶、\(item.formattedMass)、\(item.periodLabel)、実測\(item.measuredPebbleCount)粒、手動\(item.manualPebbleCount)粒",
                table: "Log",
                comment: "VoiceOver crystal row: the gems in the crystal (e.g. 10粒), its mass, its dates, then how many were timed and how many added manually"
            )
        }
        return String(
            localized: "\(CountText.gems(item.pebbleCount))の結晶、\(item.formattedMass)、\(item.periodLabel)、実測\(item.measuredPebbleCount)粒、手動\(item.manualPebbleCount)粒、金\(item.goldPebbleCount)粒、虹\(item.prismPebbleCount)粒",
            table: "Log",
            comment: "VoiceOver crystal row: the gems in the crystal (e.g. 10粒), its mass, its dates, then how many were timed, added manually, gold and rainbow"
        )
    }

    @ViewBuilder
    private var compositionBadges: some View {
        AggregateStatBadge(
            symbol: "timer",
            text: String(localized: "実測 \(item.measuredPebbleCount)", table: "Log", comment: "Crystal badge: how many of its gems were timed")
        )
        AggregateStatBadge(
            symbol: "hand.tap",
            text: String(localized: "手動 \(item.manualPebbleCount)", table: "Log", comment: "Crystal badge: how many of its gems were added manually")
        )
        if RareRewardReleasePolicy.isEnabled {
            AggregateStatBadge(
                symbol: "sparkles",
                text: String(localized: "金 \(item.goldPebbleCount)", table: "Log", comment: "Crystal badge: how many gold gems it holds")
            )
            AggregateStatBadge(
                symbol: "rainbow",
                text: String(localized: "虹 \(item.prismPebbleCount)", table: "Log", comment: "Crystal badge: how many rainbow gems it holds")
            )
        }
    }
}

private struct AggregateArchiveSwatch: View {
    let item: LogAggregateArchiveItem

    private var colors: [Color] {
        let values = item.colorMix.prefix(5).map { Color(hex: $0.hex) }
        return values.isEmpty ? [PomoGemTheme.raised, PomoGemTheme.card] : values
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(AngularGradient(colors: colors + [colors[0]], center: .center))
            Circle()
                .fill(.black.opacity(0.22))
            ForEach(0..<min(item.level, 3), id: \.self) { ring in
                Circle()
                    .stroke(.white.opacity(0.18 + Double(ring) * 0.08), lineWidth: 1)
                    .padding(CGFloat(ring) * 4 + 3)
            }
            Text("×\(item.pebbleCount)", tableName: "Log", comment: "How many gems a crystal holds, e.g. ×10")
                .font(.system(size: item.pebbleCount >= 1_000 ? 8 : 10, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.65)
                .padding(6)
        }
        .frame(width: 50, height: 50)
        .overlay { Circle().stroke(.white.opacity(0.18), lineWidth: 1) }
        .shadow(color: colors[0].opacity(0.22), radius: 8, y: 4)
        .accessibilityHidden(true)
    }
}

private struct AggregateColorBar: View {
    let mix: [StratumColorFraction]

    var body: some View {
        GeometryReader { proxy in
            if mix.isEmpty {
                Capsule().fill(PomoGemTheme.raised)
            } else {
                HStack(spacing: 1) {
                    ForEach(Array(mix.enumerated()), id: \.offset) { _, fraction in
                        Color(hex: fraction.hex)
                            .frame(width: max(2, proxy.size.width * fraction.fraction))
                    }
                }
            }
        }
        .frame(height: 7)
        .clipShape(Capsule())
        .overlay { Capsule().stroke(.white.opacity(0.08), lineWidth: 1) }
        .accessibilityHidden(true)
    }
}

private struct AggregateStatBadge: View {
    let symbol: String
    let text: String

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(PomoGemTheme.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(PomoGemTheme.raised.opacity(0.7), in: Capsule())
    }
}

private struct SummaryTile: View {
    let label: String
    let value: String
    let symbol: String
    /// Stable across the 今週／今月 wording, for the device audit.
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Decorative. A checkmark symbol carries its own 「選択済み」
            // label and Selected trait, which `.combine` would hand to the
            // whole tile (the 完走 tile read as selected).
            Image(systemName: symbol).font(.caption).foregroundStyle(PomoGemTheme.amber)
                .accessibilityHidden(true)
            Text(value).font(.system(.headline, design: .rounded, weight: .heavy)).lineLimit(1).minimumScaleFactor(0.72)
            Text(label).font(.caption2).foregroundStyle(PomoGemTheme.muted)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(13)
        .background(PomoGemTheme.card, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

/// Neutral while the first page loads: never the empty-history copy.
private struct HistoryLoadingPlaceholder: View {
    var body: some View {
        ProgressView()
            .tint(PomoGemTheme.amber)
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
            .accessibilityLabel(Text("記録を読み込み中", tableName: "Log", comment: "VoiceOver: Log is loading"))
            .accessibilityIdentifier("log.loading")
    }
}

/// The period tiles while their page is on its way: placeholder shapes,
/// hidden from VoiceOver, under one element that says 記録 is loading. The
/// placeholder figures are no period's: 「0分、積んだ時間」 read aloud
/// would claim an empty period over years of history.
private struct LoadingSummaryTiles: ViewModifier {
    let isLoading: Bool

    func body(content: Content) -> some View {
        if isLoading {
            content
                .redacted(reason: .placeholder)
                .accessibilityHidden(true)
                .overlay {
                    Color.clear
                        .accessibilityElement()
                        .accessibilityLabel(Text("記録を読み込み中", tableName: "Log", comment: "VoiceOver: Log is loading"))
                        .accessibilityIdentifier("log.summary.loading")
                }
        } else {
            content
        }
    }
}

private struct EmptyChartMessage: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(PomoGemTheme.muted)
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
    }
}

private struct RareStat: View {
    let kind: PebbleKind
    let count: Int
    var body: some View {
        HStack(spacing: 9) {
            Circle()
                .fill(kind == .gold ? AnyShapeStyle(Color("pebble.gold")) : AnyShapeStyle(AngularGradient(colors: [.red, .yellow, .green, .blue, .purple], center: .center)))
                .frame(width: 28, height: 28)
                .shadow(color: PomoGemTheme.amber.opacity(kind == .gold ? 0.32 : 0.16), radius: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(
                    kind == .gold
                        ? String(localized: "金", table: "Log", comment: "Rare gem stat: gold gems")
                        : String(localized: "虹", table: "Log", comment: "Rare gem stat: rainbow gems")
                )
                .font(.caption2)
                .foregroundStyle(PomoGemTheme.muted)
                Text("×\(count)", tableName: "Log", comment: "How many gems a crystal holds, e.g. ×10").font(.system(.headline, design: .rounded, weight: .heavy))
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct AchievementEditSelection: Identifiable {
    let id: UUID
    let dataEpochID: UUID?
    let subjectID: UUID?
    /// The stone still points at a theme that was deleted in Settings.
    let subjectIsDeleted: Bool
    let subjectName: String
    let subjectColorHex: String
    let kind: AchievementKind
    let note: String
    let achievedAt: Date

    init(_ stone: AchievementStone) {
        id = stone.id
        dataEpochID = stone.dataEpochID
        subjectID = stone.subject?.id
        subjectIsDeleted = stone.subject?.deletedAt != nil
        subjectName = stone.displaySubjectName
        subjectColorHex = stone.displaySubjectColorHex
        kind = stone.kind
        note = stone.note
        achievedAt = stone.achievedAt
    }
}

private struct AchievementEditDraft {
    /// `nil` keeps the stone's current theme link and name/color snapshots.
    let subjectID: UUID?
    let kind: AchievementKind
    let note: String
    let achievedAt: Date
}

/// 「成果を編集」. Like 「成果を積む」 on Home, 「変更を保存」 is pinned above
/// the home indicator, and above the keyboard while the memo is being typed:
/// on an iPhone SE the keyboard used to cover it at the bottom of the form.
private struct AchievementEditorSheet: View {
    private static let noteFieldScrollID = "achievement.editor.note-field"

    let selection: AchievementEditSelection
    let subjects: [Subject]
    let onSave: (AchievementEditDraft) -> String?
    let onDelete: () -> String?

    /// Stands for "keep this stone's theme as it is" when that theme is not
    /// among the offered ones (deleted in Settings, or not linked on this
    /// iPhone). It never equals a live theme's ID, so "a theme is selected"
    /// still decides whether 変更を保存 is available.
    private let keptSubjectChoiceID: UUID?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// The menu symbols grow with the text, so their column does too.
    @ScaledMetric(relativeTo: .body) private var menuSymbolWidth: CGFloat = 22
    @State private var selectedSubjectID: UUID?
    @State private var kind: AchievementKind
    @State private var note: String
    @State private var achievedAt: Date
    @State private var errorMessage: String?
    @State private var confirmsDeletion = false
    @State private var isCommitting = false
    @State private var noteIsFocused = false

    init(
        selection: AchievementEditSelection,
        subjects: [Subject],
        onSave: @escaping (AchievementEditDraft) -> String?,
        onDelete: @escaping () -> String?
    ) {
        self.selection = selection
        self.subjects = subjects
        self.onSave = onSave
        self.onDelete = onDelete
        // Never fall back to an unrelated theme: a stone whose theme is not
        // offered starts on "keep as it is", so saving a memo or date fix
        // cannot silently relabel it. Any live theme stays one tap away.
        let offeredSubjectID = selection.subjectID.flatMap { id in
            subjects.contains(where: { $0.id == id }) ? id : nil
        }
        // A stone that lost its link (never a deleted theme) may relink to
        // the live theme with the same name and color: nothing visible moves.
        let matchingSubjectID = selection.subjectID == nil
            ? subjects.first(where: {
                $0.safeDisplayName == selection.subjectName
                    && $0.colorHex.caseInsensitiveCompare(selection.subjectColorHex) == .orderedSame
            })?.id
            : nil
        let keptChoiceID = offeredSubjectID == nil && matchingSubjectID == nil
            ? (selection.subjectID ?? selection.id)
            : nil
        keptSubjectChoiceID = keptChoiceID
        _selectedSubjectID = State(
            initialValue: offeredSubjectID ?? matchingSubjectID ?? keptChoiceID
        )
        _kind = State(initialValue: selection.kind)
        _note = State(initialValue: selection.note)
        _achievedAt = State(initialValue: min(selection.achievedAt, .now))
    }

    private var selectedSubject: Subject? {
        subjects.first { $0.id == selectedSubjectID }
    }

    private var keepsOriginalSubject: Bool {
        keptSubjectChoiceID != nil && selectedSubjectID == keptSubjectChoiceID
    }

    private var selectedSubjectTitle: String? {
        keepsOriginalSubject ? keptSubjectDisplayName : selectedSubject?.localizedDisplayName
    }

    private var keptSubjectDisplayName: String {
        SubjectNamePolicy.localizedDisplayName(selection.subjectName, subjectID: selection.subjectID)
    }

    private var keptSubjectMenuTitle: String {
        selection.subjectIsDeleted
            ? String(localized: "\(keptSubjectDisplayName)（削除した取り組み）", table: "Log", comment: "Milestone editor theme menu: keep the milestone's deleted theme; the argument is the theme name")
            : String(localized: "\(keptSubjectDisplayName)（今のまま）", table: "Log", comment: "Milestone editor theme menu: keep the milestone's theme as it is; the argument is the theme name")
    }

    private var keptSubjectNotice: String {
        selection.subjectIsDeleted
            ? String(localized: "「\(keptSubjectDisplayName)」は設定で削除した取り組みです。ほかの取り組みを選ばなければ、このまま残ります。", table: "Log", comment: "Milestone editor: why a deleted theme is shown; the argument is the theme name")
            : String(localized: "「\(keptSubjectDisplayName)」は今の取り組み一覧にありません。ほかの取り組みを選ばなければ、このまま残ります。", table: "Log", comment: "Milestone editor: why a theme missing from the list is shown; the argument is the theme name")
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    editorHeader
                    typeEditor
                    subjectEditor
                    noteEditor
                        .id(Self.noteFieldScrollID)
                    dateEditor

                    Label(
                        String(localized: "記念石は0gです。編集・削除しても、集中時間・質量・通常の粒数は変わりません。", table: "Log"),
                        systemImage: "checkmark.shield.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(PomoGemTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)

                    // Deleting stays at the end of the form, away from the
                    // pinned 変更を保存.
                    Button(role: .destructive) {
                        confirmsDeletion = true
                    } label: {
                        Label(String(localized: "この記念石を削除", table: "Log", comment: "Button in the milestone editor"), systemImage: "trash")
                    }
                    .buttonStyle(PomoGemDestructiveButtonStyle())
                    .disabled(isCommitting)
                    .accessibilityIdentifier("achievement.editor.delete")
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.immediately)
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                saveBar
            }
            // With the keyboard up on a small phone only a sliver is left
            // above the pinned bar, and the system counts a field half under
            // the bar as visible. Bring the whole memo field above the bar,
            // and again when the bar grows to explain an over-long memo.
            .onChange(of: noteIsFocused) { _, focused in
                guard focused else { return }
                revealNoteField(scrollProxy, after: .milliseconds(350))
            }
            .onChange(of: AchievementNotePolicy.isTooLong(note)) { _, _ in
                guard noteIsFocused else { return }
                revealNoteField(scrollProxy, after: .milliseconds(50))
            }
            }
            .background(NightBackground())
            .navigationTitle(Text("成果を編集", tableName: "Log", comment: "Title of the milestone stone editor"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    PomoGemSheetCloseButton(
                        accessibilityIdentifier: "achievement.editor.close"
                    ) {
                        dismiss()
                    }
                    .disabled(isCommitting)
                }
            }
            .alert(
                String(localized: "この記念石を削除しますか？", table: "Log", comment: "Alert title before deleting a milestone stone"),
                isPresented: $confirmsDeletion
            ) {
                Button(String(localized: "削除", table: "Log", comment: "Alert button: delete the milestone stone"), role: .destructive) { delete() }
                    .accessibilityIdentifier("achievement.editor.confirm-delete")
                Button(String(localized: "キャンセル", table: "Log", comment: "Alert button: keep the milestone stone"), role: .cancel) {}
            } message: {
                Text("記録・瓶・共有から非表示になります。質量は変わりません。削除直後は記録画面で元に戻せます。", tableName: "Log")
            }
        }
    }

    private var editorHeader: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [Color(hex: kind.gemEdgeHex), Color(hex: kind.gemBaseHex)],
                            center: .topLeading,
                            startRadius: 0,
                            endRadius: 34
                        )
                    )
                Text(kind.shortMark)
                    .font(.system(size: kind == .perfectScore ? 10 : 18, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
            }
            .frame(width: 46, height: 46)
            .shadow(color: Color(hex: kind.gemGlowHex).opacity(0.4), radius: 10)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                SectionEyebrow(text: String(localized: "記念石", table: "Log", comment: "Eyebrow over an achievement stone being edited"))
                Text(AchievementStone.sanitizedNote(note).isEmpty ? kind.title : AchievementStone.sanitizedNote(note))
                    .pomogemSectionTitle(size: 22)
                    .lineLimit(2)
            }
        }
    }

    private var typeEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            editorLabel(String(localized: "種類", table: "Log", comment: "Milestone editor: label of the kind menu (100点, 試験合格, …)"))
            Menu {
                ForEach(AchievementKind.allCases) { candidate in
                    Button {
                        kind = candidate
                    } label: {
                        if candidate == kind {
                            Label(candidate.title, systemImage: "checkmark")
                        } else {
                            Text(candidate.title)
                        }
                    }
                }
            } label: {
                editorMenuLabel(
                    title: kind.title,
                    colorHex: kind.gemBaseHex,
                    symbol: kind.systemImage
                )
            }
            .accessibilityLabel(String(localized: "種類、\(kind.title)", table: "Log", comment: "VoiceOver: the milestone's kind menu; the argument is the chosen kind"))
            .accessibilityHint(Text("記念石の種類を変更できます", tableName: "Log", comment: "VoiceOver hint on the milestone's kind menu"))
            .accessibilityIdentifier("achievement.editor.kind")
        }
    }

    private var subjectEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            editorLabel(String(localized: "取り組み", table: "Log", comment: "Milestone editor: label of the theme menu"))
            Menu {
                if let keptSubjectChoiceID {
                    Button {
                        selectedSubjectID = keptSubjectChoiceID
                    } label: {
                        if keepsOriginalSubject {
                            Label(keptSubjectMenuTitle, systemImage: "checkmark")
                        } else {
                            Text(keptSubjectMenuTitle)
                        }
                    }
                }
                ForEach(subjects) { subject in
                    Button {
                        selectedSubjectID = subject.id
                    } label: {
                        if selectedSubjectID == subject.id {
                            Label(subject.localizedDisplayName, systemImage: "checkmark")
                        } else {
                            Text(subject.localizedDisplayName)
                        }
                    }
                }
            } label: {
                editorMenuLabel(
                    title: selectedSubjectTitle ?? String(localized: "取り組みを選択", table: "Log", comment: "Milestone editor theme menu when no theme is chosen"),
                    colorHex: keepsOriginalSubject
                        ? selection.subjectColorHex
                        : (selectedSubject?.colorHex ?? Constants.Color.textMute),
                    symbol: "folder.fill"
                )
            }
            .disabled(subjects.isEmpty && keptSubjectChoiceID == nil)
            .accessibilityLabel(
                selectedSubjectTitle.map {
                    String(localized: "取り組み、\($0)", table: "Log", comment: "VoiceOver: the milestone's theme menu; the argument is the chosen theme")
                } ?? String(localized: "取り組み、未選択", table: "Log", comment: "VoiceOver: the milestone's theme menu with no theme chosen")
            )
            .accessibilityHint(
                subjects.isEmpty
                    ? (keptSubjectChoiceID == nil
                        ? String(localized: "取り組みがないため変更できません", table: "Log", comment: "VoiceOver hint: there are no themes, so the menu is disabled")
                        : String(localized: "ほかに選べる取り組みはありません", table: "Log", comment: "VoiceOver hint: no other theme to choose"))
                    : String(localized: "成果を結びつける取り組みを変更できます", table: "Log", comment: "VoiceOver hint on the milestone's theme menu")
            )
            .accessibilityIdentifier("achievement.editor.subject")

            if keepsOriginalSubject {
                Text(keptSubjectNotice)
                    .font(.caption)
                    .foregroundStyle(PomoGemTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("achievement.editor.kept-subject")
            }
        }
    }

    private var noteEditor: some View {
        // Kept as typed (spaces and IME composition included); bounded when
        // saved. See AchievementNotePolicy.
        AchievementNoteField(
            title: String(localized: "成果メモ（任意）", table: "Log", comment: "Milestone editor: title of the optional note field"),
            placeholder: kind.notePlaceholder,
            text: $note,
            accessibilityIdentifier: "achievement.editor.note",
            onFocusChange: { noteIsFocused = $0 }
        )
    }

    /// The pinned bar. Why 変更を保存 is unavailable, or why saving failed,
    /// sits right above it, as in 「成果を積む」.
    private var saveBar: some View {
        VStack(spacing: 8) {
            AchievementNoteLimitMessage(text: note)
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.red.opacity(0.9))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("achievement.editor.error")
            }
            Button {
                save()
            } label: {
                if isCommitting {
                    ProgressView().tint(PomoGemTheme.background)
                } else {
                    Label(String(localized: "変更を保存", table: "Log", comment: "Button: save the milestone edits"), systemImage: "checkmark.circle.fill")
                }
            }
            .buttonStyle(PomoGemPrimaryButtonStyle())
            .disabled(selectedSubjectID == nil || isCommitting || AchievementNotePolicy.isTooLong(note))
            .accessibilityIdentifier("achievement.editor.save")
        }
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .top) {
            Divider().overlay(PomoGemTheme.glassEdge.opacity(0.16))
        }
    }

    private func revealNoteField(_ scrollProxy: ScrollViewProxy, after delay: Duration) {
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard noteIsFocused else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                // nil: the least scroll that shows the whole field, so
                // nothing moves on a phone where it is already clear.
                scrollProxy.scrollTo(Self.noteFieldScrollID, anchor: nil)
            }
        }
    }

    private var dateEditor: some View {
        let title = String(localized: "達成した日", table: "Log", comment: "Milestone editor: the date the achievement happened")
        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                // The compact picker keeps its full width, so beside it the
                // label broke into 「Dat」「e」「Ach…」, and on an iPhone SE at
                // the largest size the row pushed the whole form past the
                // screen edges. At these sizes the label sits above the date,
                // and the date stops growing at a size that still fits.
                VStack(alignment: .leading, spacing: 10) {
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityHidden(true)
                    dateField(title)
                        .labelsHidden()
                        .dynamicTypeSize(...DynamicTypeSize.accessibility3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                dateField(title)
            }
        }
        .padding(14)
        .background(PomoGemTheme.raised, in: RoundedRectangle(cornerRadius: 12))
    }

    private func dateField(_ title: String) -> some View {
        DatePicker(
            title,
            selection: $achievedAt,
            in: ...Date.now,
            displayedComponents: .date
        )
        .datePickerStyle(.compact)
        .accessibilityIdentifier("achievement.editor.date")
    }

    private func editorLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.bold))
            .foregroundStyle(PomoGemTheme.muted)
    }

    private func editorMenuLabel(
        title: String,
        colorHex: String,
        symbol: String
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(Color(hex: colorHex))
                .frame(width: menuSymbolWidth)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(.body, design: .rounded, weight: .bold))
                .foregroundStyle(PomoGemTheme.text)
            Spacer()
            Image(systemName: "chevron.up.chevron.down")
                .font(.caption)
                .foregroundStyle(PomoGemTheme.muted)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 50)
        .background(PomoGemTheme.raised, in: RoundedRectangle(cornerRadius: 12))
    }

    private func save() {
        guard !isCommitting, let selectedSubjectID else { return }
        isCommitting = true
        errorMessage = onSave(AchievementEditDraft(
            subjectID: selectedSubjectID == keptSubjectChoiceID ? nil : selectedSubjectID,
            kind: kind,
            note: note,
            achievedAt: achievedAt
        ))
        isCommitting = false
        if errorMessage == nil { dismiss() }
    }

    private func delete() {
        guard !isCommitting else { return }
        isCommitting = true
        errorMessage = onDelete()
        isCommitting = false
        if errorMessage == nil { dismiss() }
    }
}

private struct AchievementHistoryRow: View {
    let stone: AchievementStone

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                // The date goes under the names: beside them, large text
                // squeezed an English date into 「Sep」「28,」「2026」 and the
                // title into a word per line.
                HStack(alignment: .top, spacing: 12) {
                    gem
                    VStack(alignment: .leading, spacing: 3) {
                        names
                        date
                    }
                    Spacer(minLength: 0)
                }
            } else {
                HStack(spacing: 12) {
                    gem
                    names
                    Spacer()
                    date
                }
            }
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(
            localized: "\(stone.localizedDisplaySubjectName)、\(stone.kind.title)、\(stone.displayTitle)、\(stone.achievedAt.formatted(date: .long, time: .omitted))",
            table: "Log",
            comment: "VoiceOver milestone row: theme, kind, title, date"
        ))
    }

    private var gem: some View {
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(hex: stone.kind.gemEdgeHex),
                            Color(hex: stone.kind.gemBaseHex)
                        ],
                        center: .topLeading,
                        startRadius: 0,
                        endRadius: 30
                    )
                )
            Circle()
                .stroke(Color(hex: stone.kind.gemEdgeHex), lineWidth: 2)
            Text(stone.kind.shortMark)
                .font(.system(size: stone.kind == .perfectScore ? 8 : 15, weight: .heavy, design: .rounded))
                .foregroundStyle(.white)
        }
        .frame(width: 34, height: 34)
        .shadow(color: Color(hex: stone.kind.gemGlowHex).opacity(0.42), radius: 8)
        .accessibilityHidden(true)
    }

    private var names: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(stone.displayTitle)
                .font(.subheadline.weight(.semibold))
            Text(ListText.compact([stone.localizedDisplaySubjectName, stone.kind.title]))
                .font(.caption)
                .foregroundStyle(PomoGemTheme.muted)
        }
    }

    private var date: some View {
        Text(stone.achievedAt.formatted(date: .abbreviated, time: .omitted))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(PomoGemTheme.muted)
    }
}
