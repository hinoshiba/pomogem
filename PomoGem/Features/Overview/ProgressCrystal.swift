import Foundation
import SwiftUI
import UIKit

/// Human-readable, monotonic presentation rules for decimal aggregates.
///
/// The stored hierarchy remains exact (`pebbleCount` is never rounded). These
/// rules only make a long-lived jar legible at a glance: a ×100_000 aggregate
/// should feel more important than ×10 without becoming a larger physics body
/// that jams the bottle.
enum AggregatePresentation {
    /// 「×10」「×1千」「×35.1万」「×1億」; en "×10", "×1K", "×351K", "×100M".
    ///
    /// Japanese groups by 千・万・億 and English by thousand, million and
    /// billion, so the scale itself differs by language: English uses
    /// Foundation's compact notation instead of a translated suffix.
    static func countLabel(_ pebbleCount: Int, locale: Locale = PomoGemLocale.current) -> String {
        let count = max(0, pebbleCount)
        guard PomoGemLocale.composesJapanese(locale) else {
            guard count >= 1_000 else { return "×\(count)" }
            return "×" + count.formatted(.number.notation(.compactName).locale(locale))
        }
        // l10n-ignore-begin: Japanese myriad units, composed here like the formatting helpers
        switch count {
        case 100_000_000...:
            return "×\(scaled(count, divisor: 100_000_000))億"
        case 10_000...:
            return "×\(scaled(count, divisor: 10_000))万"
        case 1_000...:
            return "×\(scaled(count, divisor: 1_000))千"
        default:
            return "×\(count)"
        }
        // l10n-ignore-end
    }

    static func title(level: Int) -> String {
        switch max(1, level) {
        case 1: String(localized: "結晶", table: "Progress", comment: "Name of a level-1 crystal (10 gems); also a noun inside sentences")
        case 2: String(localized: "星片", table: "Progress", comment: "Name of a level-2 crystal (100 gems)")
        case 3: String(localized: "星晶", table: "Progress", comment: "Name of a level-3 crystal (1,000 gems)")
        case 4: String(localized: "星核", table: "Progress", comment: "Name of a level-4 crystal (10,000 gems)")
        case 5: String(localized: "軌道核", table: "Progress", comment: "Name of a level-5 crystal (100,000 gems)")
        case 6: String(localized: "星冠", table: "Progress", comment: "Name of a level-6 crystal (a million gems)")
        case 7: String(localized: "光脈核", table: "Progress", comment: "Name of a level-7 crystal (ten million gems)")
        default: String(localized: "永続核", table: "Progress", comment: "Name of the highest crystal level")
        }
    }

    static func ringCount(level: Int) -> Int {
        min(max(level, 1), 6)
    }

    static func facetCount(level: Int) -> Int {
        min(
            NonnegativeIntPolicy.adding(
                4,
                NonnegativeIntPolicy.multiplying(max(level, 1), 2)
            ),
            20
        )
    }

    static func coreBlendAmount(level: Int) -> CGFloat {
        max(0.07, 0.18 - CGFloat(max(level, 1) - 1) * 0.025)
    }

    static func glowScale(level: Int, containsRare: Bool) -> CGFloat {
        min(0.64, 0.16 + CGFloat(max(level, 1)) * 0.055 + (containsRare ? 0.06 : 0))
    }

    private static func scaled(_ count: Int, divisor: Int) -> String {
        if count.isMultiple(of: divisor) {
            return String(count / divisor)
        }
        let value = Double(count) / Double(divisor)
        return String(format: "%.1f", value)
            .replacingOccurrences(of: ".0", with: "")
    }
}

/// Sentences the crystal hierarchy repeats (the completion card, the Home
/// HUD and the jar's time core), each one format string.
enum FusionHierarchyText {
    /// 「×10へ 1/10」; en "1/10 toward ×10".
    static func toward(_ destination: String, _ done: Int, of needed: Int) -> String {
        String(
            localized: "\(destination)へ \(done)/\(needed)",
            table: "Progress",
            comment: "Progress toward a crystal: its size (e.g. ×10), then gems in / gems needed"
        )
    }

    /// 「あと1粒で2段融合」: one more gem completes several crystal levels.
    static func cascade(remaining: Int, levels: Int) -> String {
        String(
            localized: "あと\(CountText.gems(remaining))で\(levels)段融合",
            table: "Progress",
            comment: "Gems left (e.g. 1粒) until several crystal levels complete at once; the second argument is the number of levels (2 or more)"
        )
    }
}

/// A week is a forgiving context cue, not a streak. Missing a day never
/// removes progress; this helper only counts completions inside the calendar's
/// current week and is deterministic across DST and locale changes.
enum WeeklyProgressPolicy {
    struct GrowthState: Equatable, Sendable {
        let outerLitFacetCount: Int
        let activeLayerLitFacetCount: Int
        let completedLayerCount: Int
        let visibleRingCount: Int
    }

    /// The one definition of 「今週」 for every screen: the calendar week that
    /// contains `date`, starting on the person's first weekday. Log, the
    /// completion card and 積み上がり all use it, so their weekly numbers
    /// describe the same days.
    static func week(
        containing date: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) -> DateInterval? {
        calendar.dateInterval(of: .weekOfYear, for: date)
    }

    // The first instant of the following week belongs to that week only.
    static func includes(_ date: Date, in week: DateInterval) -> Bool {
        date >= week.start && date < week.end
    }

    static func completionCount(
        dates: [Date],
        at referenceDate: Date = .now,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Int {
        guard let interval = week(containing: referenceDate, calendar: calendar) else {
            return 0
        }
        return dates.reduce(into: 0) { count, date in
            if includes(date, in: interval) { count += 1 }
        }
    }

    static func litFacetCount(for completionCount: Int, maximum: Int = 12) -> Int {
        min(max(0, completionCount), max(1, maximum))
    }

    /// Completion 13 must not look identical to completion 12. The first
    /// twelve facets remain permanently lit; later completions grow a bright
    /// inner layer and leave a ring behind whenever another twelve complete.
    /// This is cumulative context, never a daily streak or a loss state.
    static func growthState(for completionCount: Int, maximum: Int = 12) -> GrowthState {
        let facetMaximum = max(1, maximum)
        let count = max(0, completionCount)
        guard count > 0 else {
            return GrowthState(
                outerLitFacetCount: 0,
                activeLayerLitFacetCount: 0,
                completedLayerCount: 0,
                visibleRingCount: 0
            )
        }

        let completedLayerCount = (count - 1) / facetMaximum
        return GrowthState(
            outerLitFacetCount: min(count, facetMaximum),
            activeLayerLitFacetCount: completedLayerCount == 0
                ? 0
                : ((count - 1) % facetMaximum) + 1,
            completedLayerCount: completedLayerCount,
            visibleRingCount: min(completedLayerCount, 5)
        )
    }
}

/// The deterministic reward bridge shown immediately after a measured focus.
/// It makes the next ten-to-one transformation visible without introducing a
/// second currency, a streak, or an uncertain target.
struct FusionRewardBridgeState: Equatable, Sendable {
    let totalPebbleCount: Int
    let durableHorizon: FusionHierarchyHorizon
    let immediateHorizon: FusionHierarchyHorizon
    /// A non-empty value means the just-added particle closed one or more
    /// decimal carries. The bridge deliberately freezes the completed beat at
    /// 10/10 instead of instantly resetting to the next, more distant tier.
    let completedFusionLevels: [Int]

    var isFusionComplete: Bool { !completedFusionLevels.isEmpty }

    var destinationLabel: String {
        AggregatePresentation.countLabel(destinationPebbleCount)
    }

    var destinationLevel: Int {
        completedFusionLevels.last ?? immediateHorizon.destinationLevel
    }

    var destinationPebbleCount: Int {
        guard let completedLevel = completedFusionLevels.last else {
            return immediateHorizon.destinationPebbleCount
        }
        return Self.decimalUnit(at: completedLevel)
    }

    var litSlotCount: Int {
        if isFusionComplete { return immediateHorizon.requiredSourceUnitCount }
        return min(
            max(0, immediateHorizon.sourceUnitCount),
            immediateHorizon.requiredSourceUnitCount
        )
    }

    var progressLabel: String {
        if isFusionComplete {
            return String(
                localized: "\(destinationLabel)完成 \(litSlotCount)/\(immediateHorizon.requiredSourceUnitCount)",
                table: "Progress",
                comment: "A crystal just completed: its size (e.g. ×10), then gems in / gems needed (10/10)"
            )
        }
        return FusionHierarchyText.toward(
            destinationLabel,
            litSlotCount,
            of: immediateHorizon.requiredSourceUnitCount
        )
    }

    var nextStepLabel: String {
        if isFusionComplete {
            if completedFusionLevels.count > 1 {
                return String(
                    localized: "\(completedFusionLevels.count)段融合が完成。小さな一粒も消えていません",
                    table: "Progress",
                    comment: "Several crystal levels completed at once; the argument is how many levels"
                )
            }
            return String(localized: "10粒がひとつの結晶に。中の一粒と質量はそのまま", table: "Progress")
        }
        let remaining = max(1, immediateHorizon.remainingPebbleCount)
        if immediateHorizon.cascadingDestinationLevels.count > 1 {
            return FusionHierarchyText.cascade(
                remaining: remaining,
                levels: immediateHorizon.cascadingDestinationLevels.count
            )
        }
        return String(localized: "次の結晶まで、あと\(remaining)粒", table: "Progress", comment: "Next step toward the next crystal; the argument is a gem count")
    }

    /// The first line always rewards the smallest current effort. A separate,
    /// quieter line preserves the broader ×100/×1,000 context without making
    /// particles 11...19 look identical to one another.
    var longTermContextLabel: String? {
        let destination = AggregatePresentation.countLabel(durableHorizon.destinationPebbleCount)
        let done = durableHorizon.sourceUnitCount
        let needed = durableHorizon.requiredSourceUnitCount
        if isFusionComplete {
            return String(
                localized: "次は\(destination)へ \(done)/\(needed)",
                table: "Progress",
                comment: "After a crystal completes, the next larger one: its size (e.g. ×100), then crystals in / needed"
            )
        }
        guard durableHorizon.destinationPebbleCount != immediateHorizon.destinationPebbleCount
        else { return nil }
        return String(
            localized: "長期：\(destination)へ \(done)/\(needed)",
            table: "Progress",
            comment: "The long-term crystal: its size (e.g. ×100), then crystals in / needed"
        )
    }

    private static func decimalUnit(at level: Int) -> Int {
        guard level > 0 else { return 1 }
        return (0..<level).reduce(1) { value, _ in value * FusionHierarchyPresentation.fanIn }
    }
}

/// Copy and slot state for the post-focus bridge. A partial CloudKit
/// projection is intentionally not treated as an exact decimal digit: a known
/// lower bound of 10 can later become 11 and would otherwise appear to regress
/// from 10/10 to 1/10. The just-finished effort remains certain, so the partial
/// state celebrates only that particle until the hierarchy is exact again.
struct FusionRewardBridgeDisplayState: Equatable, Sendable {
    // The English eyebrows (「NEXT CRYSTAL」「CRYSTAL SYNC」) are gone: the
    // completion card lost them when it was rebuilt around this focus's own
    // gem (Docs/GemExperienceDesign.md, round 15), and Home reads none.
    let progressLabel: String
    let nextStepLabel: String
    let longTermContextLabel: String?
    let litSlotCount: Int?
    let accessibilityLabel: String
}

enum FusionRewardBridgePresentation {
    static func state(totalPebbleCount: Int) -> FusionRewardBridgeState {
        let hierarchy = FusionHierarchyPresentation.snapshot(
            totalPebbleCount: totalPebbleCount
        )
        let completedFusionLevels = completedLevels(
            totalPebbleCount: hierarchy.totalPebbleCount
        )
        return FusionRewardBridgeState(
            totalPebbleCount: hierarchy.totalPebbleCount,
            durableHorizon: hierarchy.homeFusionHorizon,
            immediateHorizon: hierarchy.nextFusionHorizon,
            completedFusionLevels: completedFusionLevels
        )
    }

    static func display(
        state: FusionRewardBridgeState,
        projectionIsLowerBound: Bool
    ) -> FusionRewardBridgeDisplayState {
        guard projectionIsLowerBound else {
            let accessibilityLabel = state.longTermContextLabel.map {
                String(
                    localized: "結晶の進み、\(state.progressLabel)、\(state.nextStepLabel)、\($0)",
                    table: "Progress",
                    comment: "VoiceOver: crystal progress, the next step and the long-term crystal"
                )
            } ?? String(
                localized: "結晶の進み、\(state.progressLabel)、\(state.nextStepLabel)",
                table: "Progress",
                comment: "VoiceOver: crystal progress and the next step"
            )
            return FusionRewardBridgeDisplayState(
                progressLabel: state.progressLabel,
                nextStepLabel: state.nextStepLabel,
                longTermContextLabel: state.longTermContextLabel,
                litSlotCount: state.litSlotCount,
                accessibilityLabel: accessibilityLabel
            )
        }

        return FusionRewardBridgeDisplayState(
            progressLabel: String(localized: "今回 +1粒", table: "Progress", comment: "After a focus while crystals are re-counted: this session added one gem"),
            nextStepLabel: String(localized: "結晶進捗を整理中", table: "Progress", comment: "Crystal progress is being re-counted"),
            longTermContextLabel: String(localized: "保存データの読み込み後に正確な位置を表示します", table: "Progress"),
            litSlotCount: nil,
            accessibilityLabel: String(localized: "今回の完走で1粒追加。結晶進捗を整理中です", table: "Progress")
        )
    }

    private static func completedLevels(totalPebbleCount: Int) -> [Int] {
        guard totalPebbleCount > 0 else { return [] }
        var remaining = totalPebbleCount
        var level = 0
        while remaining.isMultiple(of: FusionHierarchyPresentation.fanIn) {
            level += 1
            remaining /= FusionHierarchyPresentation.fanIn
        }
        return level > 0 ? Array(1...level) : []
    }
}

/// Copy and a continuous fraction for the duration-normalized Reward Bridge.
/// This lives beside the count-based bridge so a receipt written by an older
/// build can still render its original, internally consistent payload.
struct EffortProgressDisplayState: Equatable, Sendable {
    // No English eyebrow (「TIME CORE」), as `FusionRewardBridgeDisplayState`.
    let progressLabel: String
    let nextStepLabel: String
    let longTermContextLabel: String?
    let progressFraction: Double?
    let accessibilityLabel: String
}

enum EffortProgressPresentation {
    static func display(
        snapshot: EffortProgressSnapshot,
        projectionIsLowerBound: Bool
    ) -> EffortProgressDisplayState {
        let contribution = formattedDuration(grams: snapshot.latestContributionGrams)
        let accountingDisclosure = String(
            localized: "粒は1完走につき1つ。核の進みは集中時間で計算します",
            table: "Progress",
            comment: "Why gems and the time core differ: one gem per completed focus, the core grows with focus time"
        )

        guard !projectionIsLowerBound else {
            return EffortProgressDisplayState(
                progressLabel: String(localized: "今回 +\(contribution)", table: "Progress", comment: "After a focus while the time core is re-counted: the time this session added"),
                nextStepLabel: String(localized: "時間の核を整理中", table: "Progress", comment: "The time core is being re-counted"),
                longTermContextLabel: accountingDisclosure,
                progressFraction: nil,
                accessibilityLabel: String(
                    localized: "今回の完走で\(contribution)を追加。時間の核を整理中。\(accountingDisclosure)",
                    table: "Progress",
                    comment: "VoiceOver after a focus while the time core is re-counted: the time added, then the one-gem-per-focus explanation"
                )
            )
        }

        let level = max(1, snapshot.displayedTargetLevel)
        let state: EffortProgressDisplayState
        if snapshot.crossedMilestoneGrams != nil {
            let overflow = snapshot.overflowGrams
            let nextStep = overflow > 0
                ? String(localized: "超過した\(formattedDuration(grams: overflow))も次の段へ保持", table: "Progress", comment: "Time core reached: the time beyond it carries over to the next stage")
                : String(localized: "到達分は次の段の進みとして保持", table: "Progress", comment: "Time core reached exactly: the time carries over to the next stage")
            state = EffortProgressDisplayState(
                progressLabel: level == 1
                    ? String(localized: "最初の時間の核 到達", table: "Progress", comment: "The first time core was reached")
                    : String(localized: "時間の核・\(level)段目 到達", table: "Progress", comment: "A later time core was reached; the argument is its stage"),
                nextStepLabel: nextStep,
                longTermContextLabel: String(
                    localized: "次：\(formattedDuration(grams: snapshot.totalGrams)) / \(formattedDuration(grams: snapshot.nextTargetGrams))",
                    table: "Progress",
                    comment: "Toward the next time core: focus time so far / time it needs"
                ),
                progressFraction: 1,
                accessibilityLabel: ""
            )
        } else {
            let done = formattedDuration(grams: snapshot.displayedProgressGrams)
            let needed = formattedDuration(grams: snapshot.displayedTargetGrams)
            state = EffortProgressDisplayState(
                progressLabel: level == 1
                    ? String(localized: "最初の時間の核へ \(done) / \(needed)", table: "Progress", comment: "Toward the first time core: focus time so far / time it needs")
                    : String(localized: "時間の核・\(level)段目へ \(done) / \(needed)", table: "Progress", comment: "Toward a later time core: its stage, then focus time so far / time it needs"),
                nextStepLabel: String(
                    localized: "あと\(formattedDuration(grams: snapshot.remainingGrams))",
                    table: "Progress",
                    comment: "Time left to the next time core"
                ),
                longTermContextLabel: accountingDisclosure,
                progressFraction: snapshot.progressFraction,
                accessibilityLabel: ""
            )
        }

        let accessibilityLabel = state.longTermContextLabel.map {
            String(
                localized: "時間の核、\(state.progressLabel)、\(state.nextStepLabel)、\($0)",
                table: "Progress",
                comment: "VoiceOver: time core progress, the next step and a note"
            )
        } ?? String(
            localized: "時間の核、\(state.progressLabel)、\(state.nextStepLabel)",
            table: "Progress",
            comment: "VoiceOver: time core progress and the next step"
        )
        return EffortProgressDisplayState(
            progressLabel: state.progressLabel,
            nextStepLabel: state.nextStepLabel,
            longTermContextLabel: state.longTermContextLabel,
            progressFraction: state.progressFraction,
            accessibilityLabel: accessibilityLabel
        )
    }

    /// The time core a rail or a sentence leads to: 「最初の時間の核」,
    /// 「時間の核・2段目」. English is a lower-case noun phrase ("the first
    /// time core", "time core stage 2") for use inside a sentence.
    static func targetTitle(level: Int) -> String {
        let level = max(1, level)
        return level == 1
            ? String(localized: "最初の時間の核", table: "Progress", comment: "The first time core, as a noun inside a sentence (e.g. before まで)")
            : String(localized: "時間の核・\(level)段目", table: "Progress", comment: "A later time core, as a noun inside a sentence; the argument is its stage")
    }

    static func formattedDuration(grams rawGrams: Int) -> String {
        let grams = max(0, rawGrams)
        guard grams.isMultiple(of: Constants.Mass.gramsPerMinute) else {
            return String(
                localized: "\(MassText.grams(value: grams))相当",
                table: "Progress",
                comment: "A focus time that is not a whole number of minutes, shown as its mass: %@ is the mass (1,234g)"
            )
        }
        return DurationPresentation.focusLabel(grams: grams)
    }

    static func formattedStandardUnits(grams: Int) -> String {
        let units = EffortProgressPolicy.standardUnitEquivalent(totalGrams: grams)
        var value = String(
            format: "%.2f",
            locale: Locale(identifier: "en_US_POSIX"),
            units
        )
        while value.hasSuffix("0"), !value.hasSuffix(".0") {
            value.removeLast()
        }
        return String(
            localized: "\(value)標準単位",
            table: "Progress",
            comment: "A mass in standard units (250 g each); the argument is a decimal such as 1.0 or 2.4"
        )
    }

    static func formattedMass(grams rawGrams: Int) -> String {
        let grams = max(0, rawGrams)
        guard grams >= 1_000 else { return MassText.grams(value: grams) }
        return MassText.kilograms(fromGrams: grams, fractionDigits: 0...2)
    }
}

/// Exact visual semantics for the ten-to-one hand-off. The orbit is not a
/// second currency: every lit source is a persisted unit from the decimal
/// hierarchy, and the centre names the deterministic destination. Keeping the
/// state pure lets unit tests prove that the visual never invents progress
/// during partial CloudKit projection.
struct FusionOrbitStageState: Equatable, Sendable {
    let slotCount: Int
    let litSlotCount: Int?
    let destinationLevel: Int
    let destinationPebbleCount: Int
    let isFusionComplete: Bool
    /// Whether the centre is a persisted form rather than only the outlined
    /// destination of the active ten-to-one carry. This cannot be inferred
    /// from `isFusionComplete`: the lifetime camera deliberately avoids the
    /// one-shot completion flare while still showing a real existing core.
    let destinationMaterialized: Bool
    let emphasizesLatestSource: Bool

    var latestLitSlotIndex: Int? {
        guard let litSlotCount, litSlotCount > 0 else { return nil }
        return min(slotCount, litSlotCount) - 1
    }

    var progressFraction: Double? {
        guard let litSlotCount else { return nil }
        return Double(min(slotCount, max(0, litSlotCount))) / Double(max(1, slotCount))
    }

    var animationKey: String {
        "\(litSlotCount.map(String.init) ?? "sync")-\(destinationLevel)-\(destinationPebbleCount)-\(isFusionComplete)-\(destinationMaterialized)-\(emphasizesLatestSource)"
    }
}

enum FusionOrbitStagePresentation {
    static let slotCount = FusionHierarchyPresentation.fanIn

    static func bridge(
        state: FusionRewardBridgeState,
        projectionIsLowerBound: Bool
    ) -> FusionOrbitStageState {
        FusionOrbitStageState(
            slotCount: slotCount,
            litSlotCount: projectionIsLowerBound ? nil : state.litSlotCount,
            destinationLevel: max(1, state.destinationLevel),
            destinationPebbleCount: max(1, state.destinationPebbleCount),
            isFusionComplete: !projectionIsLowerBound && state.isFusionComplete,
            destinationMaterialized: !projectionIsLowerBound && state.isFusionComplete,
            emphasizesLatestSource: !projectionIsLowerBound
        )
    }

    static func completedAggregate(
        pebbleCount: Int,
        level: Int? = nil
    ) -> FusionOrbitStageState {
        let safeCount = max(1, pebbleCount)
        return FusionOrbitStageState(
            slotCount: slotCount,
            litSlotCount: slotCount,
            destinationLevel: max(
                1,
                level ?? StrataMath.decimalAggregateLevel(forPebbleCount: safeCount)
            ),
            destinationPebbleCount: safeCount,
            isFusionComplete: true,
            destinationMaterialized: true,
            emphasizesLatestSource: false
        )
    }

    /// Long-range camera over the same decimal hierarchy. The centre is the
    /// accumulated lifetime core; the ten satellites show the active durable
    /// digit toward the next larger form. It is deterministic and never plays
    /// the one-time completion flare merely because the overview was opened.
    static func lifetime(
        totalPebbleCount: Int,
        totalGrams: Int? = nil,
        projectionIsLowerBound: Bool
    ) -> FusionOrbitStageState {
        let safeCount = max(0, totalPebbleCount)
        if let totalGrams {
            let effort = EffortProgressPolicy.snapshot(totalGrams: totalGrams)
            let equivalentCount = max(
                1,
                Int(
                    EffortProgressPolicy.standardUnitEquivalent(totalGrams: totalGrams)
                        .rounded(.down)
                )
            )
            return FusionOrbitStageState(
                slotCount: slotCount,
                litSlotCount: projectionIsLowerBound
                    ? nil
                    : min(
                        slotCount,
                        max(
                            0,
                            Int(
                                (effort.progressFraction * Double(slotCount))
                                    .rounded(.down)
                            )
                        )
                    ),
                destinationLevel: EffortConstellationPresentation.coreLevel(
                    totalPebbleCount: equivalentCount
                ),
                destinationPebbleCount: equivalentCount,
                isFusionComplete: false,
                destinationMaterialized: max(0, totalGrams)
                    >= EffortProgressPolicy.firstMilestoneGrams,
                emphasizesLatestSource: false
            )
        }
        let hierarchy = FusionHierarchyPresentation.snapshot(
            totalPebbleCount: safeCount
        )
        let horizon = hierarchy.homeFusionHorizon
        return FusionOrbitStageState(
            slotCount: slotCount,
            litSlotCount: projectionIsLowerBound
                ? nil
                : min(slotCount, max(0, horizon.sourceUnitCount)),
            destinationLevel: EffortConstellationPresentation.coreLevel(
                totalPebbleCount: safeCount
            ),
            destinationPebbleCount: max(1, safeCount),
            isFusionComplete: false,
            destinationMaterialized: safeCount >= FusionHierarchyPresentation.fanIn,
            emphasizesLatestSource: false
        )
    }
}

enum FusionOrbitStageScale: Sendable {
    case compact
    case hero
    case chronicle

    var sourceDiameterFactor: CGFloat {
        switch self {
        case .compact: 0.105
        case .hero: 0.112
        case .chronicle: 0.094
        }
    }

    var incompleteCoreFactor: CGFloat {
        switch self {
        case .compact: 0.24
        case .hero: 0.27
        case .chronicle: 0.47
        }
    }

    var completeCoreFactor: CGFloat {
        switch self {
        case .compact: 0.39
        case .hero: 0.43
        case .chronicle: 0.47
        }
    }
}

/// A single, finite success beat: the newest source appears, and a completed
/// set briefly converges before returning to a readable ten-under-one
/// diagram.
/// There is no idle roulette, near miss, or endless chase animation. Reduce
/// Motion renders the same final meaning without interpolation.
struct FusionOrbitStage: View {
    let state: FusionOrbitStageState
    let colorHex: String
    var scale: FusionOrbitStageScale = .compact
    /// Grams the destination crystal holds (its rung follows grams, D8);
    /// defaults to its pebble count of 25-minute gems.
    var destinationGrams: Int? = nil
    /// The destination's own colours, as Home shows the same object: the
    /// lifetime fan for the time core (`JarLifetimeCorePresentation`), the
    /// crystal's colour mix for a ×N. Empty falls back to `colorHex`.
    var colorShares: [GemColorShare] = []

    private var destinationShares: [GemColorShare] {
        colorShares.isEmpty ? [GemColorShare(hex: colorHex, fraction: 1)] : colorShares
    }

    /// The source slots take the destination's colours in proportion (a
    /// ×10 of six coral and four blue gems shows six coral and four blue
    /// sources), laid out in share order from 12 o'clock.
    static func sourceHexes(shares: [GemColorShare], count: Int) -> [String] {
        let valid = shares.filter { $0.fraction > 0 }
        guard count > 0, !valid.isEmpty else { return [] }
        let total = valid.reduce(0) { $0 + $1.fraction }
        var counts = valid.map { Int(($0.fraction / total * Double(count)).rounded(.down)) }
        let order = valid.indices.sorted {
            let a = valid[$0].fraction / total * Double(count) - Double(counts[$0])
            let b = valid[$1].fraction / total * Double(count) - Double(counts[$1])
            return a == b ? $0 < $1 : a > b
        }
        var remaining = count - counts.reduce(0, +)
        var cursor = 0
        while remaining > 0 {
            counts[order[cursor % order.count]] += 1
            remaining -= 1
            cursor += 1
        }
        return zip(valid, counts).flatMap { Array(repeating: $0.0.hex, count: $0.1) }
    }

    private var sourceHexes: [String] {
        Self.sourceHexes(shares: destinationShares, count: state.slotCount)
    }

    /// Where source `index` of `count` rests (round 12): a loose bowl from
    /// the left, under the crystal, to the right (y down, degrees; 192° is
    /// a little above 9 o'clock, −12° a little above 3 o'clock), each gem a
    /// few degrees and a few percent off the even curve, so the set reads
    /// as a handful of gems, never as a wheel.
    static func sourceSlot(index: Int, count: Int) -> (degrees: Double, reach: CGFloat) {
        let angleJitter: [Double] = [2, -3, 1.5, -2, 3, -1.5, 2.5, -3, 1, -2]
        let reachJitter: [CGFloat] = [1.0, 0.93, 0.98, 0.91, 0.97, 0.92, 0.99, 0.9, 0.96, 1.0]
        let slots = max(1, count)
        let step = slots > 1 ? 204 / Double(slots - 1) : 0
        let degrees = 192 - Double(index) * step + angleJitter[index % angleJitter.count]
        return (degrees, reachJitter[index % reachJitter.count])
    }

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    /// UI tests force Reduce Motion through this seam (as Home and the jar do).
    @Environment(\.pomogemReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(JarEffectsIntensity.defaultsKey) private var effectsIntensity: JarEffectsIntensity = .standard
    @State private var latestSourceIsVisible = false
    @State private var convergencePulse = false
    @State private var completionFlareIsVisible = false

    /// 演出の強さ in effect (D17): Reduce Motion implies 控えめ, which pulls
    /// the ten in less, swells the crystal less, draws no rays and dims the
    /// glow (`JarEffectsIntensity.fusionSheet`).
    private var effects: JarEffectsIntensity {
        .resolved(preference: effectsIntensity, reduceMotion: reduceMotion)
    }

    var body: some View {
        GeometryReader { proxy in
            let dimension = min(proxy.size.width, proxy.size.height)
            let fraction = CGFloat(state.progressFraction ?? 0)
            let baseRadius = dimension * 0.405
            let beat = effects.fusionSheet
            let halo = Double(effects.haloScale)
            let orbitRadius = state.isFusionComplete && convergencePulse
                ? dimension * beat.convergedOrbit
                : baseRadius
            let sourceDiameter = max(8, dimension * scale.sourceDiameterFactor)
            let coreFactor = state.isFusionComplete
                ? scale.completeCoreFactor
                : scale.incompleteCoreFactor + fraction * 0.055
            let coreDiameter = dimension * coreFactor

            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color.white.opacity((completionFlareIsVisible ? 0.18 : 0.04) * halo),
                                Color(hex: colorHex).opacity((reduceTransparency ? 0.10 : 0.30) * halo),
                                PomoGemTheme.auroraViolet.opacity((reduceTransparency ? 0.03 : 0.13) * halo),
                                .clear
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: dimension * 0.54
                        )
                    )
                    .frame(width: dimension * 1.12, height: dimension * 1.12)
                    .blur(radius: reduceTransparency ? 1 : 8)

                // Round 12 (casino review): no ring line and no progress arc
                // (the lit gems carry the progress), and the ten rest in a
                // loose bowl under the crystal, like the jar's pile under the
                // core, instead of a wheel of ten evenly spaced around it
                // (Docs/GemExperienceDesign.md §7.14).
                ForEach(0 ..< state.slotCount, id: \.self) { index in
                    let slot = Self.sourceSlot(index: index, count: state.slotCount)
                    let angle = Angle.degrees(slot.degrees)
                    let isLit = state.litSlotCount.map { index < $0 } ?? false
                    let isLatest = state.emphasizesLatestSource
                        && index == state.latestLitSlotIndex

                    FusionOrbitSourceGem(
                        colorHex: index < sourceHexes.count ? sourceHexes[index] : colorHex,
                        variant: index,
                        isLit: isLit,
                        isLatest: isLatest && !state.isFusionComplete,
                        highContrast: colorSchemeContrast == .increased
                    )
                    .frame(width: sourceDiameter, height: sourceDiameter)
                    .scaleEffect(
                        isLatest && !latestSourceIsVisible
                            ? 0.18
                            : (state.isFusionComplete && convergencePulse ? 0.80 : 1)
                    )
                    .opacity(
                        isLatest && !latestSourceIsVisible
                            ? 0
                            : (isLit ? 1 : (state.litSlotCount == nil ? 0.28 : 0.46))
                    )
                    .offset(
                        x: CGFloat(cos(angle.radians)) * orbitRadius * slot.reach,
                        y: CGFloat(sin(angle.radians)) * orbitRadius * slot.reach
                    )
                }

                completionFlare(dimension: dimension)

                Group {
                    if state.destinationMaterialized, scale == .chronicle {
                        // The Overview's lifetime camera: the time core.
                        LifetimeCorePrism(
                            colorShares: destinationShares,
                            level: state.destinationLevel
                        )
                    } else if state.destinationMaterialized {
                        // A formed crystal: the Home jar's ×N art.
                        GemArtworkStone(
                            spec: GemArtworkStone.aggregateSpec(
                                grams: destinationGrams
                                    ?? state.destinationPebbleCount * Constants.Mass.measuredPebbleGrams,
                                colors: destinationShares,
                                variant: state.destinationLevel
                            )
                        )
                    } else {
                        FusionDestinationVessel(
                            colorHex: colorHex,
                            level: state.destinationLevel,
                            isSyncing: state.litSlotCount == nil
                        )
                    }
                }
                .frame(width: coreDiameter, height: coreDiameter)
                .scaleEffect(state.isFusionComplete && convergencePulse ? beat.coreSwell : 1)
                .opacity(state.litSlotCount == nil ? 0.66 : 1)
                .shadow(
                    color: Color(hex: colorHex).opacity(
                        (state.destinationMaterialized
                            ? (state.isFusionComplete ? 0.86 : 0.50)
                            : 0.22) * halo
                    ),
                    radius: (state.destinationMaterialized
                        ? (state.isFusionComplete ? 16 : 9)
                        : 4) * (0.5 + 0.5 * CGFloat(halo))
                )
            }
            .frame(width: dimension, height: dimension)
            // The bowl hangs below the crystal: lift the pair so the set,
            // not the crystal alone, sits in the middle of the stage.
            .offset(y: -dimension * 0.1)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .task(id: state.animationKey) {
            await performEntrance()
        }
        .onChange(of: reduceMotion) { _, _ in
            settleForCurrentMotionPreference()
        }
    }

    @ViewBuilder
    private func completionFlare(dimension: CGFloat) -> some View {
        if state.isFusionComplete, effects.fusionSheet.showsRays {
            ForEach(0 ..< 4, id: \.self) { index in
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.92), .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: dimension * 0.72, height: max(0.8, dimension * 0.009))
                    .rotationEffect(.degrees(Double(index) * 45))
                    .scaleEffect(completionFlareIsVisible ? 1 : 0.22)
                    .opacity(completionFlareIsVisible ? 0.64 : 0)
            }
        }
    }

    @MainActor
    private func performEntrance() async {
        latestSourceIsVisible = reduceMotion
        convergencePulse = false
        completionFlareIsVisible = reduceMotion && state.isFusionComplete
        guard !reduceMotion else { return }

        // 標準 springs; 控えめ uses short eases and holds (D17).
        let beat = effects.fusionSheet
        let springs = beat.usesSprings
        withAnimation(springs ? .spring(response: 0.34, dampingFraction: 0.66) : .easeOut(duration: 0.18)) {
            latestSourceIsVisible = true
        }
        guard state.isFusionComplete else { return }

        try? await Task.sleep(for: .seconds(beat.convergenceDelay))
        guard !Task.isCancelled else { return }
        withAnimation(springs ? .spring(response: 0.42, dampingFraction: 0.72) : .easeInOut(duration: 0.22)) {
            convergencePulse = true
            completionFlareIsVisible = true
        }
        try? await Task.sleep(for: .seconds(beat.convergenceHold))
        guard !Task.isCancelled else { return }
        withAnimation(springs ? .spring(response: 0.52, dampingFraction: 0.78) : .easeOut(duration: 0.22)) {
            convergencePulse = false
        }
        try? await Task.sleep(for: .seconds(beat.releaseHold))
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: springs ? 0.36 : 0.2)) {
            completionFlareIsVisible = false
        }
    }

    private func settleForCurrentMotionPreference() {
        guard reduceMotion else { return }
        latestSourceIsVisible = true
        convergencePulse = false
        completionFlareIsVisible = state.isFusionComplete
    }
}

/// An honest preview of an unproven decimal destination. It deliberately
/// avoids the filled facets and bright highlight of a persisted prism: before
/// the first guaranteed carry, or while an active Reward Bridge cannot certify
/// its just-added carry, the centre is only a translucent vessel waiting to be
/// formed. A lifetime lower bound of ten or more already proves a real core.
private struct FusionDestinationVessel: View {
    let colorHex: String
    let level: Int
    let isSyncing: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, proxy.size.height)
            let shape = LifetimeCoreShape(pointCount: max(8, min(14, 8 + level)))
            let outlineOpacity = colorSchemeContrast == .increased ? 0.86 : 0.58

            ZStack {
                shape
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(hex: colorHex).opacity(
                                    reduceTransparency ? 0.10 : 0.045
                                ),
                                .clear
                            ],
                            center: .center,
                            startRadius: 0,
                            endRadius: size * 0.56
                        )
                    )

                shape
                    .stroke(
                        LinearGradient(
                            colors: [
                                .white.opacity(outlineOpacity),
                                Color(hex: colorHex).opacity(outlineOpacity),
                                PomoGemTheme.auroraViolet.opacity(outlineOpacity * 0.72)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        style: StrokeStyle(
                            lineWidth: max(1, size * 0.042),
                            lineCap: .round,
                            dash: isSyncing ? [2, 3.5] : [3.5, 2.5]
                        )
                    )

                shape
                    .stroke(
                        Color.white.opacity(colorSchemeContrast == .increased ? 0.36 : 0.13),
                        lineWidth: max(0.6, size * 0.015)
                    )
                    .scaleEffect(0.68)
            }
        }
        .accessibilityHidden(true)
    }
}

/// One source gem of a ten-to-one carry: the Home jar's own loose-gem art.
/// A waiting slot is the same stone, colourless and faint.
private struct FusionOrbitSourceGem: View {
    let colorHex: String
    let variant: Int
    let isLit: Bool
    let isLatest: Bool
    let highContrast: Bool

    var body: some View {
        ZStack {
            GemArtworkStone(
                spec: GemArtworkStone.looseSpec(hex: colorHex, variant: variant),
                glowHex: isLit ? colorHex : nil,
                glowOpacity: 0.36,
                // A waiting slot is colourless: it belongs to no theme yet.
                themeMarks: isLit ? nil : false
            )
            .saturation(isLit ? 1 : 0)
            .opacity(isLit ? 1 : (highContrast ? 0.70 : 0.45))

            if isLatest {
                Circle()
                    .stroke(Color.white.opacity(0.74), lineWidth: 0.8)
                    .padding(-4)
            }
        }
    }
}

/// 「積み上がりの光」 drawn as a gem bed: small faceted crystal chips that
/// lie behind the physics bodies (Docs/EngagementArchitecture.md §3.2).
///
/// The only inputs are lifetime study grams and the lifetime mass-weighted
/// theme mix (the same fan as the time core). Body count, decimal digits,
/// rarity and fusion timing cannot reach it, so ten bodies fusing into one
/// leave the bed exactly as it was, and Screen Time obstacles (no study
/// mass, no theme) never feed it. Growth is logarithmic and capped.
struct JarGemBedState: Equatable, Sendable {
    let totalGrams: Int
    /// 0…1 share of the capped height (0 at or below 250 g).
    let growthFraction: Double
    /// 0…`JarGemBedPresentation.heightBucketCount`; one baked texture each.
    let heightBucket: Int
    /// The twenty 5 % colour slots of the lifetime fan (chip colours).
    let slotHexes: [String]

    var isVisible: Bool { heightBucket > 0 }

    /// Bed height inside a jar interior of `interiorHeight` points. Nothing
    /// ever rises above `JarGemBedPresentation.capFraction` of it, so the
    /// foreground keeps its free space.
    func height(interiorHeight: CGFloat) -> CGFloat {
        let cap = max(0, interiorHeight) * JarGemBedPresentation.capFraction
        return (cap * CGFloat(heightBucket) / CGFloat(JarGemBedPresentation.heightBucketCount)).rounded()
    }
}

enum JarGemBedPresentation {
    /// Up to 250 g (one ordinary focus) the jar keeps its ordinary glow.
    static let baselineGrams = JarAccumulationPresencePresentation.baselineGrams
    /// The same distant ceiling as the accumulation presence: a million
    /// ordinary focuses fill the bed to its cap.
    static let saturationGrams = JarAccumulationPresencePresentation.saturationGrams
    /// Highest share of the jar interior the bed may cover.
    static let capFraction: CGFloat = 0.18
    static let heightBucketCount = 24

    static func state(totalGrams rawTotalGrams: Int, colorShares: [GemColorShare]) -> JarGemBedState {
        let totalGrams = max(0, rawTotalGrams)
        let slots = GemArtwork.coreSlotHexes(shares: colorShares)
        guard totalGrams > baselineGrams else {
            return JarGemBedState(totalGrams: totalGrams, growthFraction: 0, heightBucket: 0, slotHexes: slots)
        }
        // Six decades from one focus to the cap, then a square root so the
        // first kilograms already read as a bed (3.75 kg ≈ 44 %, 250 kg ≈
        // 71 %, 2.5 t ≈ 82 %). Monotone, and never above 1.
        let decades = log10(Double(saturationGrams) / Double(baselineGrams))
        let progress = min(1, max(0, log10(Double(totalGrams) / Double(baselineGrams)) / decades))
        let growth = progress.squareRoot()
        let bucket = min(heightBucketCount, max(1, Int((growth * Double(heightBucketCount)).rounded(.up))))
        return JarGemBedState(
            totalGrams: totalGrams,
            growthFraction: growth,
            heightBucket: bucket,
            slotHexes: slots
        )
    }

    /// The bed to show while the projection may still be incomplete. A
    /// provisional projection (CloudKit verification pending, or a local
    /// page that is only a lower bound) counts fewer grams than the store
    /// holds, so it may only ever raise the bed: the bed that is already on
    /// screen stays until a verified projection says otherwise. Once the
    /// projection is verified the bed follows it exactly (it is lower only
    /// when the person really deleted records, §9.1).
    static func displayed(
        current: JarGemBedState,
        shown: JarGemBedState?,
        isProvisional: Bool
    ) -> JarGemBedState {
        guard isProvisional, let shown, shown.heightBucket > current.heightBucket else {
            return current
        }
        return shown
    }
}

/// Pure, bounded geometry for the jar's non-physical accumulation memory.
///
/// `totalGrams` is the only input. In particular, live SpriteKit body count,
/// decimal digits, rarity, and the current aggregation phase cannot change
/// this state. A carry that replaces many movable bodies with one aggregate
/// therefore leaves the optical mass intact while the foreground stays free
/// to roll, bounce, and respond to tilt.
struct JarAccumulationPresenceState: Equatable, Sendable {
    let totalGrams: Int
    let presenceFraction: Double
    let fieldDiameterFactor: Double
    let shelfHeightFactor: Double
    let fieldOpacity: Double
    /// The repeating, human-scale bottle fill. Every 2,500g starts a fresh
    /// cycle, independent of the much longer decimal hierarchy below.
    let cycleProgressFraction: Double
    let completedCycleCount: Int
    let nextCycleBoundaryGrams: Int?
    let lastCompletedCycleBoundaryGrams: Int?
    let isCycleBoundary: Bool
    /// Durable decimal tiers (2.5kg, 25kg, 250kg...) remain separate from the
    /// repeating bottle fill, so a daily user does not wait years to see a full
    /// bottle while long-term achievements still leave permanent traces.
    let majorMilestoneProgressFraction: Double
    let nextMajorMilestoneGrams: Int?
    let lastCompletedMajorMilestoneGrams: Int?
    let completedMajorMilestoneCount: Int
    let visibleMajorMilestoneTraceCount: Int
    let isMajorMilestoneBoundary: Bool

    var isVisible: Bool { totalGrams > 0 }

    // Compatibility names keep the planning surface on the long-term tier
    // until it can present the repeating cycle and the tier side by side.
    var milestoneProgressFraction: Double { majorMilestoneProgressFraction }
    var nextMilestoneGrams: Int? { nextMajorMilestoneGrams }
    var lastCompletedMilestoneGrams: Int? { lastCompletedMajorMilestoneGrams }
    var completedMilestoneCount: Int { completedMajorMilestoneCount }
    var visibleMilestoneTraceCount: Int { visibleMajorMilestoneTraceCount }
    var isMilestoneBoundary: Bool { isMajorMilestoneBoundary }
}

struct JarAccumulationCycleBeat: Equatable, Sendable {
    let cycleBoundaryGrams: Int
    let completedCycleCount: Int
    let crossedCycleCount: Int
}

struct JarAccumulationMilestoneBeat: Equatable, Sendable {
    let milestoneGrams: Int
    let completedMilestoneCount: Int
    let crossedMilestoneCount: Int
}

struct JarAccumulationPresenceLayoutState: Equatable, Sendable {
    let centerGlowOpacityScale: Double
    let traceBandYFraction: Double
}

enum JarAccumulationPresenceLayoutPresentation {
    static func state(showsLifetimeCore: Bool) -> JarAccumulationPresenceLayoutState {
        JarAccumulationPresenceLayoutState(
            // The particle field remains legible at full strength. Only the
            // redundant central glow recedes behind an already materialized
            // lifetime core.
            centerGlowOpacityScale: showsLifetimeCore ? 0.18 : 1,
            // With a core, the narrow band immediately below the neck stays
            // clear of both lower label plates. Before a core exists, the trace
            // can remain near the base where the original accumulation cue lived.
            traceBandYFraction: showsLifetimeCore ? 0.075 : 0.86
        )
    }

    /// Stage y (SwiftUI, y down) of the 「瓶N杯」 chip's centre: the light
    /// field is the bottle's height less 28 pt, centred in the stage. Home's
    /// metric HUD follows the bottle's mouth
    /// (`HomeView.jarMetricHUDTopInset(stageHeight:)`), so with a core the
    /// chip stays above 「積み上げた集中」 at every stage height
    /// (walk-std-09; before the HUD followed the mouth, a stage taller than
    /// the bottle put the chip on it).
    static func cycleChipCenterY(stageHeight: CGFloat, showsLifetimeCore: Bool) -> CGFloat {
        let bottleHeight = min(Constants.Jar.height, max(1, stageHeight))
        let lightFieldHeight = max(1, bottleHeight - 28)
        let lightFieldTop = (stageHeight - lightFieldHeight) / 2
        return lightFieldTop
            + lightFieldHeight * CGFloat(state(showsLifetimeCore: showsLifetimeCore).traceBandYFraction)
    }
}

struct JarAccumulationLightFieldState: Equatable, Sendable {
    let activeCycleFillFraction: Double
    let completionOverlayFillFraction: Double?
}

enum JarAccumulationLightFieldPresentation {
    static func state(
        presence: JarAccumulationPresenceState,
        cycleBeat: JarAccumulationCycleBeat?
    ) -> JarAccumulationLightFieldState {
        JarAccumulationLightFieldState(
            activeCycleFillFraction: min(
                1,
                max(0, presence.cycleProgressFraction)
            ),
            // A crossing with overflow briefly shows the completed full vessel
            // over the already-carried remainder. Removing the overlay reveals
            // that remainder without animating the fill backwards.
            completionOverlayFillFraction: cycleBeat == nil ? nil : 1
        )
    }
}

enum JarAccumulationPresencePresentation {
    /// One ordinary measured focus establishes the quiet baseline. The field
    /// continues to distinguish smaller custom/manual masses instead of
    /// rounding them up to a particle count.
    static let baselineGrams = EffortProgressPolicy.standardUnitGrams
    /// A million ordinary measured focuses is a deliberately distant visual
    /// ceiling. Reaching it fills the bounded optical field; later effort is
    /// still preserved numerically and in the hierarchy without growing UI.
    static let saturationGrams = Constants.Mass.measuredPebbleGrams * 1_000_000
    /// Ten ordinary 25-minute equivalents. This is intentionally fixed rather
    /// than decimal: at one 25-minute focus per day a full bottle returns every
    /// ten days, even after decades of accumulated work.
    static let cycleGrams = EffortProgressPolicy.firstMilestoneGrams

    static func state(
        totalGrams rawTotalGrams: Int,
        effortSnapshot suppliedEffortSnapshot: EffortProgressSnapshot? = nil
    ) -> JarAccumulationPresenceState {
        let totalGrams = max(0, rawTotalGrams)
        let effortSnapshot = resolvedEffortSnapshot(
            totalGrams: totalGrams,
            supplied: suppliedEffortSnapshot
        )
        let cycle = cycleState(totalGrams: totalGrams)
        let majorMilestone = majorMilestoneState(totalGrams: totalGrams)
        guard totalGrams > 0 else {
            return JarAccumulationPresenceState(
                totalGrams: 0,
                presenceFraction: 0,
                fieldDiameterFactor: 0,
                shelfHeightFactor: 0,
                fieldOpacity: 0,
                cycleProgressFraction: cycle.progressFraction,
                completedCycleCount: cycle.completedCount,
                nextCycleBoundaryGrams: cycle.nextBoundaryGrams,
                lastCompletedCycleBoundaryGrams: cycle.lastCompletedBoundaryGrams,
                isCycleBoundary: cycle.isBoundary,
                majorMilestoneProgressFraction: effortSnapshot.progressFraction,
                nextMajorMilestoneGrams: majorMilestone.nextGrams,
                lastCompletedMajorMilestoneGrams: majorMilestone.lastCompletedGrams,
                completedMajorMilestoneCount: majorMilestone.completedCount,
                visibleMajorMilestoneTraceCount: 0,
                isMajorMilestoneBoundary: majorMilestone.isBoundary
            )
        }

        let presence: Double
        if totalGrams <= baselineGrams {
            // `log1p` makes the very first real gram visible while keeping the
            // 250g reference particle deliberately quiet at 18%.
            let initialProgress = log1p(Double(totalGrams))
                / log1p(Double(baselineGrams))
            presence = 0.06 + initialProgress * 0.12
        } else {
            // Six decades separate the baseline from the cap. Logarithmic
            // growth keeps the forty-year fixture legible without letting the
            // backdrop become a second, ever-growing jar.
            let baselineExponent = log10(Double(baselineGrams))
            let saturationExponent = log10(Double(saturationGrams))
            let logarithmicProgress = min(
                1,
                max(
                    0,
                    (log10(Double(totalGrams)) - baselineExponent)
                        / (saturationExponent - baselineExponent)
                )
            )
            presence = 0.18 + logarithmicProgress * 0.82
        }

        return JarAccumulationPresenceState(
            totalGrams: totalGrams,
            presenceFraction: presence,
            fieldDiameterFactor: 0.74 + presence * 0.60,
            shelfHeightFactor: 0.10 + presence * 0.08,
            fieldOpacity: 0.48 + presence * 0.36,
            cycleProgressFraction: cycle.progressFraction,
            completedCycleCount: cycle.completedCount,
            nextCycleBoundaryGrams: cycle.nextBoundaryGrams,
            lastCompletedCycleBoundaryGrams: cycle.lastCompletedBoundaryGrams,
            isCycleBoundary: cycle.isBoundary,
            majorMilestoneProgressFraction: effortSnapshot.progressFraction,
            nextMajorMilestoneGrams: majorMilestone.nextGrams,
            lastCompletedMajorMilestoneGrams: majorMilestone.lastCompletedGrams,
            completedMajorMilestoneCount: majorMilestone.completedCount,
            visibleMajorMilestoneTraceCount: min(majorMilestone.completedCount, 6),
            isMajorMilestoneBoundary: majorMilestone.isBoundary
        )
    }

    /// One deterministic snapshot is shared by the presence field and the
    /// lifetime core. Exact decimal tiers retain a complete 100% frame and the
    /// following target at the same time; ordinary values remain lifetime
    /// snapshots of the next tier.
    static func effortSnapshot(totalGrams rawTotalGrams: Int) -> EffortProgressSnapshot {
        let totalGrams = max(0, rawTotalGrams)
        let majorMilestone = majorMilestoneState(totalGrams: totalGrams)
        let lifetimeSnapshot = EffortProgressPolicy.snapshot(totalGrams: totalGrams)
        guard majorMilestone.isBoundary,
              let completedGrams = majorMilestone.lastCompletedGrams
        else { return lifetimeSnapshot }

        // This is a static presentation hold, not a newly observed crossing.
        // Keeping `crossedMilestoneGrams` nil prevents a restored view from
        // replaying receipt semantics while both jar layers still render 100%.
        return EffortProgressSnapshot(
            totalGrams: totalGrams,
            latestContributionGrams: 0,
            displayedTargetLevel: majorMilestone.completedCount,
            displayedTargetGrams: completedGrams,
            displayedProgressGrams: completedGrams,
            crossedMilestoneGrams: nil,
            nextTargetLevel: lifetimeSnapshot.nextTargetLevel,
            nextTargetGrams: lifetimeSnapshot.nextTargetGrams
        )
    }

    /// Detects one or more fixed 2,500g bottle-fill completions. The highest
    /// crossed boundary is used for the finite full-height beat while any
    /// overflow is already represented by the new state's cycle remainder.
    static func cycleBeat(
        previousTotalGrams rawPreviousTotalGrams: Int,
        currentTotalGrams rawCurrentTotalGrams: Int
    ) -> JarAccumulationCycleBeat? {
        let previousTotalGrams = max(0, rawPreviousTotalGrams)
        let currentTotalGrams = max(0, rawCurrentTotalGrams)
        guard currentTotalGrams > previousTotalGrams else { return nil }

        let previous = cycleState(totalGrams: previousTotalGrams)
        let current = cycleState(totalGrams: currentTotalGrams)
        let crossedCount = current.completedCount - previous.completedCount
        guard crossedCount > 0,
              let boundaryGrams = current.lastCompletedBoundaryGrams
        else { return nil }
        return JarAccumulationCycleBeat(
            cycleBoundaryGrams: boundaryGrams,
            completedCycleCount: current.completedCount,
            crossedCycleCount: crossedCount
        )
    }

    /// Detects a real threshold crossing from two persisted mass frontiers.
    /// Initial render deliberately does not call this function, so reopening
    /// an old jar cannot replay historical completion beats.
    static func milestoneBeat(
        previousTotalGrams rawPreviousTotalGrams: Int,
        currentTotalGrams rawCurrentTotalGrams: Int
    ) -> JarAccumulationMilestoneBeat? {
        let previousTotalGrams = max(0, rawPreviousTotalGrams)
        let currentTotalGrams = max(0, rawCurrentTotalGrams)
        guard currentTotalGrams > previousTotalGrams else { return nil }

        let previous = majorMilestoneState(totalGrams: previousTotalGrams)
        let current = majorMilestoneState(totalGrams: currentTotalGrams)
        let crossedCount = current.completedCount - previous.completedCount
        let effort = EffortProgressPolicy.snapshot(
            totalGrams: currentTotalGrams,
            latestContributionGrams: currentTotalGrams - previousTotalGrams
        )
        guard crossedCount > 0,
              let milestoneGrams = effort.crossedMilestoneGrams
        else { return nil }
        return JarAccumulationMilestoneBeat(
            milestoneGrams: milestoneGrams,
            completedMilestoneCount: current.completedCount,
            crossedMilestoneCount: crossedCount
        )
    }

    private struct MilestoneState {
        let progressFraction: Double
        let nextGrams: Int?
        let lastCompletedGrams: Int?
        let completedCount: Int
        let isBoundary: Bool
    }

    private struct CycleState {
        let progressFraction: Double
        let completedCount: Int
        let nextBoundaryGrams: Int?
        let lastCompletedBoundaryGrams: Int?
        let isBoundary: Bool
    }

    private static func resolvedEffortSnapshot(
        totalGrams: Int,
        supplied: EffortProgressSnapshot?
    ) -> EffortProgressSnapshot {
        guard let supplied, supplied.totalGrams == totalGrams else {
            return effortSnapshot(totalGrams: totalGrams)
        }
        return supplied
    }

    private static func cycleState(totalGrams: Int) -> CycleState {
        let completedCount = totalGrams / cycleGrams
        let remainder = totalGrams % cycleGrams
        let isBoundary = totalGrams > 0 && remainder == 0
        let progress = isBoundary
            ? 1
            : Double(remainder) / Double(cycleGrams)
        let lastCompletedBoundary = completedCount > 0
            ? totalGrams - remainder
            : nil
        let gramsUntilNext = isBoundary ? cycleGrams : cycleGrams - remainder
        let nextBoundary = totalGrams <= Int.max - gramsUntilNext
            ? totalGrams + gramsUntilNext
            : nil
        return CycleState(
            progressFraction: progress,
            completedCount: completedCount,
            nextBoundaryGrams: nextBoundary,
            lastCompletedBoundaryGrams: lastCompletedBoundary,
            isBoundary: isBoundary
        )
    }

    private static func majorMilestoneState(totalGrams: Int) -> MilestoneState {
        var next = EffortProgressPolicy.firstMilestoneGrams
        var lastCompleted: Int?
        var completedCount = 0

        while totalGrams >= next {
            lastCompleted = next
            completedCount += 1
            guard next <= Int.max / 10 else {
                let isBoundary = totalGrams == next
                return MilestoneState(
                    progressFraction: 1,
                    nextGrams: nil,
                    lastCompletedGrams: lastCompleted,
                    completedCount: completedCount,
                    isBoundary: isBoundary
                )
            }
            next *= 10
        }

        let isBoundary = lastCompleted == totalGrams
        // Preserve the just-completed 100% frame. On the following gram the
        // next decimal horizon begins at roughly 10%, while the completed trace
        // count stays permanently incremented.
        let progress = isBoundary
            ? 1
            : min(1, max(0, Double(totalGrams) / Double(next)))
        return MilestoneState(
            progressFraction: progress,
            nextGrams: next,
            lastCompletedGrams: lastCompleted,
            completedCount: completedCount,
            isBoundary: isBoundary
        )
    }
}

/// Static light retained behind the moving particle chamber. It has no hit
/// testing, SpriteKit node, physics body, or animation phase, so it cannot
/// steal gestures or visually fall backward during a decimal carry.
struct JarAccumulationPresenceBackdrop: View {
    let state: JarAccumulationPresenceState
    let colorHex: String
    let showsLifetimeCore: Bool
    /// D5: false when Home's readout above the mouth carries 「瓶N杯」
    /// (`JarFilledJarPill`) instead of this chip behind the glass.
    var showsCycleChip = true
    /// F3 (review F1, 2026-09-29): the 「N巡」 pill is part of the HUD. Held
    /// upside down, the settled pile rests against the cap, over the pill:
    /// while it does, the copy behind the scene leaves the pill out and a
    /// second copy in front of the scene draws only the pill, where it
    /// always is and at its size, over the strengthened ink scrim
    /// (`JarHUDScrimPolicy.cyclePill`).
    var cyclePill: CyclePillLayer = .behindTheScene(lifted: false)
    /// Reports the pill's frame in `JarSpriteView.stageCoordinateSpace`.
    var onCyclePillFrame: ((CGRect) -> Void)?

    enum CyclePillLayer: Equatable {
        /// The whole backdrop behind the scene; `lifted` leaves the pill
        /// out (still laid out and measured) while a front copy draws it.
        case behindTheScene(lifted: Bool)
        /// Only the pill, in front of the scene, over the strengthened ink.
        case inFrontOfTheScene
    }

    /// Where the 「N巡」 pill's centre is on a stage of `stageSize` (y down).
    static func cyclePillCenter(stageSize: CGSize, showsLifetimeCore: Bool) -> CGPoint {
        return CGPoint(
            x: stageSize.width / 2,
            y: JarAccumulationPresenceLayoutPresentation.cycleChipCenterY(
                stageHeight: stageSize.height,
                showsLifetimeCore: showsLifetimeCore
            )
        )
    }

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.pomogemReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// The app's toast (optional: previews and share renders have none).
    @Environment(AppRouter.self) private var router: AppRouter?

    private var reduceMotion: Bool {
        reduceMotionOverride ?? systemReduceMotion
    }
    @State private var lastObservedTotalGrams: Int?
    @State private var highestObservedCompletedCycleCount: Int?
    @State private var highestObservedCompletedMilestoneGrams: Int?
    @State private var cycleBeat: JarAccumulationCycleBeat?
    @State private var majorMilestoneBeat: JarAccumulationMilestoneBeat?

    var body: some View {
        GeometryReader { proxy in
            let dimension = min(190, max(150, proxy.size.width * 0.48))
            let glowDimension = dimension * CGFloat(state.fieldDiameterFactor)
            let stageHeight = min(Constants.Jar.height, max(1, proxy.size.height))
            let lightFieldHeight = max(1, stageHeight - 28)
            let lightFieldWidth = max(1, min(342, proxy.size.width - 48))
            let layout = JarAccumulationPresenceLayoutPresentation.state(
                showsLifetimeCore: showsLifetimeCore
            )
            let lightField = JarAccumulationLightFieldPresentation.state(
                presence: state,
                cycleBeat: cycleBeat
            )

            let drawsField = cyclePill != .inFrontOfTheScene
            let pillCenter = Self.cyclePillCenter(stageSize: proxy.size, showsLifetimeCore: showsLifetimeCore)
            ZStack {
                if drawsField {
                    JarAccumulationLightParticleField(
                        state: state,
                        presentation: lightField,
                        colorHex: colorHex,
                        showsMajorMilestoneBeat: majorMilestoneBeat != nil,
                        reduceTransparency: reduceTransparency
                    )
                    .frame(width: lightFieldWidth, height: lightFieldHeight)
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)

                    // This monotonic memory glow is deliberately separate from the
                    // repeating vertical fill. Once the time core exists it recedes
                    // so the two optical summaries do not wash each other out.
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color(hex: colorHex).opacity(reduceTransparency ? 0.12 : 0.25),
                                    PomoGemTheme.auroraViolet.opacity(reduceTransparency ? 0.04 : 0.11),
                                    .clear
                                ],
                                center: .center,
                                startRadius: 3,
                                endRadius: glowDimension * 0.47
                            )
                        )
                        .frame(width: glowDimension, height: glowDimension)
                        .blur(radius: reduceTransparency ? 2 : 9)
                        .opacity(
                            (reduceTransparency ? 0.76 : state.fieldOpacity)
                                * layout.centerGlowOpacityScale
                        )
                        .position(x: proxy.size.width / 2, y: proxy.size.height * 0.54)
                }

                if state.completedCycleCount > 0, showsCycleChip {
                    // 「瓶N杯」 reads at a glance; the long-term milestone traces
                    // moved to the engraved marks on the jar's copper collar.
                    JarFilledJarPill.Capsule(
                        count: state.completedCycleCount,
                        colorHex: colorHex,
                        reduceTransparency: reduceTransparency
                    )
                    .overlay {
                        Capsule()
                            .stroke(Color.white.opacity(0.16), lineWidth: 0.7)
                    }
                    .background {
                        // F3 (review F1): in front of a settled pile, the
                        // same strengthened ink as the HUD's value.
                        if cyclePill == .inFrontOfTheScene {
                            JarInkScrimShape(
                                ink: JarHUDScrimPolicy.strengthenedInk,
                                size: CGSize(width: 120, height: 64),
                                endRadius: 56
                            )
                        }
                    }
                    .onGeometryChange(for: CGRect.self) { geometry in
                        geometry.frame(in: .named(JarSpriteView.stageCoordinateSpace))
                    } action: { frame in
                        onCyclePillFrame?(frame)
                    }
                    .position(pillCenter)
                    // Round 14: a landing or manual-entry toast rests over
                    // the collar for about 3 s; the pill steps back under
                    // it instead of showing through. Lifted in front of
                    // the scene, the behind copy leaves it out (F3).
                    .opacity(router?.toast == nil && cyclePill != .behindTheScene(lifted: true) ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: router?.toast == nil)
                }
            }
        }
        // VoiceOver reads the filled-jar count from the jar itself
        // (HomeView's fusion description), not from this hidden chip.
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .onAppear {
            // Establish a baseline without replaying milestones accumulated
            // before this view was mounted or restored from persistence.
            lastObservedTotalGrams = state.totalGrams
            highestObservedCompletedCycleCount = state.completedCycleCount
            highestObservedCompletedMilestoneGrams = state.lastCompletedMajorMilestoneGrams
        }
        .onChange(of: state.totalGrams) { oldValue, newValue in
            let previous = lastObservedTotalGrams ?? oldValue
            lastObservedTotalGrams = newValue

            let newCycleBeat = JarAccumulationPresencePresentation.cycleBeat(
                previousTotalGrams: previous,
                currentTotalGrams: newValue
            )
            let newMajorMilestoneBeat = JarAccumulationPresencePresentation.milestoneBeat(
                previousTotalGrams: previous,
                currentTotalGrams: newValue
            )

            let acceptedCycleBeat = newCycleBeat.flatMap { beat in
                beat.completedCycleCount > (highestObservedCompletedCycleCount ?? 0)
                    ? beat
                    : nil
            }
            let acceptedMajorMilestoneBeat = newMajorMilestoneBeat.flatMap { beat in
                beat.milestoneGrams > (highestObservedCompletedMilestoneGrams ?? 0)
                    ? beat
                    : nil
            }
            guard acceptedCycleBeat != nil || acceptedMajorMilestoneBeat != nil else {
                return
            }

            if let acceptedCycleBeat {
                highestObservedCompletedCycleCount = acceptedCycleBeat.completedCycleCount
            }
            if let acceptedMajorMilestoneBeat {
                highestObservedCompletedMilestoneGrams = acceptedMajorMilestoneBeat.milestoneGrams
            }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.24)) {
                cycleBeat = acceptedCycleBeat
                majorMilestoneBeat = acceptedMajorMilestoneBeat
            }
        }
        .task(id: cycleBeat?.cycleBoundaryGrams ?? majorMilestoneBeat?.milestoneGrams) {
            guard cycleBeat != nil || majorMilestoneBeat != nil else { return }
            try? await Task.sleep(for: .milliseconds(1_200))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.32)) {
                cycleBeat = nil
                majorMilestoneBeat = nil
            }
        }
    }
}

/// 「瓶N杯」: how many times the jar has filled (2.5 kg each), #50's chip.
/// Behind the glass inside the jar (`JarAccumulationPresenceBackdrop`), or
/// on the first row of Home's readout above the mouth (D5). Either way it
/// steps back under a toast, which rests over the same place for about
/// 3 s, and VoiceOver reads the count from the jar itself.
struct JarFilledJarPill: View {
    let count: Int
    let colorHex: String

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.pomogemReduceMotionOverride) private var reduceMotionOverride
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// The app's toast (optional: previews and share renders have none).
    @Environment(AppRouter.self) private var router: AppRouter?

    var body: some View {
        Capsule(count: count, colorHex: colorHex, reduceTransparency: reduceTransparency)
            .opacity(router?.toast == nil ? 1 : 0)
            .animation(
                (reduceMotionOverride ?? systemReduceMotion) ? nil : .easeInOut(duration: 0.2),
                value: router?.toast == nil
            )
            .accessibilityHidden(true)
    }

    /// The chip itself, 13 pt bold with the core's colour dot.
    struct Capsule: View {
        let count: Int
        let colorHex: String
        let reduceTransparency: Bool

        var body: some View {
            HStack(spacing: 5) {
                Text(JarFilledJarPill.text(count: count))
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.9))
                Circle()
                    .fill(Color(hex: colorHex))
                    .frame(width: 6, height: 6)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                PomoGemTheme.raised.opacity(reduceTransparency ? 0.94 : 0.72),
                in: SwiftUI.Capsule()
            )
            .overlay {
                SwiftUI.Capsule()
                    .stroke(Color.white.opacity(0.16), lineWidth: 0.7)
            }
        }
    }

    static func text(count rawCount: Int) -> String {
        let cycles = max(0, rawCount)
        if cycles < 1_000 {
            return String(
                localized: "瓶\(cycles)杯",
                table: "Progress",
                comment: "Jar chip: how many times the jar has filled (2.5 kg each)"
            )
        }
        let count = AggregatePresentation.countLabel(rawCount)
        return String(
            localized: "瓶\(String(count.dropFirst()))杯",
            table: "Progress",
            comment: "Jar chip: how many times the jar has filled (2.5 kg each); the argument is a compact count of 1,000 or more such as 1.2万 (en 1.2K)"
        )
    }
}

/// A bottle-shaped optical mask. It deliberately owns neither a SpriteKit node
/// nor collision geometry; it only constrains light to the visible chamber.
private struct JarAccumulationLightFieldShape: Shape {
    func path(in rect: CGRect) -> Path {
        let centerX = rect.midX
        let neckHalfWidth = rect.width * 0.32
        let shoulderY = rect.minY + rect.height * 0.14
        let bottomRadius = min(rect.width * 0.08, rect.height * 0.07)
        var path = Path()
        path.move(to: CGPoint(x: centerX - neckHalfWidth, y: rect.minY))
        path.addLine(to: CGPoint(x: centerX + neckHalfWidth, y: rect.minY))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: shoulderY),
            control1: CGPoint(x: centerX + neckHalfWidth, y: rect.minY + rect.height * 0.07),
            control2: CGPoint(x: rect.maxX, y: rect.minY + rect.height * 0.08)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - bottomRadius))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - bottomRadius, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + bottomRadius, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - bottomRadius),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: shoulderY))
        path.addCurve(
            to: CGPoint(x: centerX - neckHalfWidth, y: rect.minY),
            control1: CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.08),
            control2: CGPoint(x: centerX - neckHalfWidth, y: rect.minY + rect.height * 0.07)
        )
        path.closeSubpath()
        return path
    }
}

/// Deterministic floating specks form a translucent progress volume. The quiet
/// full-height layer is lifetime memory; the brighter bottom-up layer is the
/// current 2,500g cycle. Neither layer is a solid floor or a physics object.
private struct JarAccumulationLightParticleField: View {
    let state: JarAccumulationPresenceState
    let presentation: JarAccumulationLightFieldState
    let colorHex: String
    let showsMajorMilestoneBeat: Bool
    let reduceTransparency: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                particleCanvas(
                    count: memoryParticleCount,
                    opacityScale: reduceTransparency ? 0.50 : 0.22,
                    whiteSparkInterval: 11
                )

                activeFill(
                    size: proxy.size,
                    fraction: presentation.activeCycleFillFraction,
                    opacityScale: reduceTransparency ? 0.88 : 0.72
                )

                if let completionFill = presentation.completionOverlayFillFraction {
                    activeFill(
                        size: proxy.size,
                        fraction: completionFill,
                        opacityScale: reduceTransparency ? 1 : 0.94
                    )
                    .transition(.opacity)
                }

                if presentation.completionOverlayFillFraction != nil {
                    JarAccumulationLightFieldShape()
                        .stroke(
                            AngularGradient(
                                colors: [
                                    Color(hex: colorHex),
                                    .white,
                                    PomoGemTheme.auroraBlue,
                                    Color(hex: colorHex)
                                ],
                                center: .center
                            ),
                            lineWidth: showsMajorMilestoneBeat
                                ? (reduceTransparency ? 3.4 : 2.8)
                                : (reduceTransparency ? 2.4 : 1.6)
                        )
                        .shadow(
                            color: Color(hex: colorHex).opacity(0.72),
                            radius: reduceTransparency ? 1 : 7
                        )
                        .transition(.opacity)
                }
            }
            .clipShape(JarAccumulationLightFieldShape())
        }
    }

    /// #FFC27A / #FF9E6B / #FFE3B0 and a cool #8ACBFF accent.
    private static let bokehGold = Color(red: 1, green: 0.761, blue: 0.478)
    private static let bokehAmber = Color(red: 1, green: 0.620, blue: 0.420)
    private static let bokehPeach = Color(red: 1, green: 0.890, blue: 0.690)
    private static let bokehCool = Color(red: 0.541, green: 0.796, blue: 1)

    private var memoryParticleCount: Int {
        min(40, max(12, Int((12 + state.presenceFraction * 28).rounded())))
    }

    private func activeFill(
        size: CGSize,
        fraction rawFraction: Double,
        opacityScale: Double
    ) -> some View {
        let fraction = min(1, max(0, rawFraction))
        return ZStack {
            JarAccumulationLightFieldShape()
                .fill(
                    LinearGradient(
                        colors: [
                            PomoGemTheme.auroraViolet.opacity(
                                reduceTransparency ? 0.06 : 0.025
                            ),
                            Color(hex: colorHex).opacity(
                                reduceTransparency ? 0.14 : 0.075
                            ),
                            PomoGemTheme.auroraBlue.opacity(
                                reduceTransparency ? 0.11 : 0.055
                            )
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            // Denser than the lifetime memory layer: the current cycle is
            // the warm, lit volume the gems rest in.
            particleCanvas(
                count: 40,
                opacityScale: opacityScale,
                whiteSparkInterval: 7
            )
        }
        // A feathered (24 pt) top edge: the cycle rises like light, never as
        // a hard seam across the core or the numbers.
        .mask(alignment: .bottom) {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: fraction > 0 ? 24 : 0)
                Rectangle()
                    .frame(height: max(0, size.height * CGFloat(fraction) - 12))
            }
        }
    }

    private func particleCanvas(
        count: Int,
        opacityScale: Double,
        whiteSparkInterval: Int
    ) -> some View {
        Canvas { context, size in
            guard count > 0 else { return }
            for index in 0 ..< count {
                // Coprime strides (moduli larger than any count, so no two
                // specks share a position) spread points reproducibly without
                // a random seed or changing positions between renders.
                let xUnit = (Double((index * 37 + 17) % 107) + 0.5) / 108
                let heightUnit = (Double((index * 53 + 29) % 109) + 0.5) / 110
                // Gold dust rises from the pile: 60 % in the lowest 35 % of
                // the field, 30 % in the middle band, 10 % above.
                let heightFromBottom: Double
                if heightUnit < 0.6 {
                    heightFromBottom = heightUnit / 0.6 * 0.35
                } else if heightUnit < 0.9 {
                    heightFromBottom = 0.35 + (heightUnit - 0.6) / 0.3 * 0.35
                } else {
                    heightFromBottom = 0.70 + (heightUnit - 0.9) / 0.1 * 0.30
                }
                let yUnit = 1 - heightFromBottom
                // Out-of-focus bokeh: 2–7 pt soft discs, warm with one in ten
                // cool, as in a lit showcase.
                let diameter = CGFloat(2 + (index * 7) % 6)
                let alpha = (0.25 + Double((index * 11) % 12) / 11 * 0.55) * opacityScale
                let rect = CGRect(
                    x: size.width * CGFloat(xUnit) - diameter / 2,
                    y: size.height * CGFloat(yUnit) - diameter / 2,
                    width: diameter,
                    height: diameter
                )
                let tone: Color
                switch index % 10 {
                case 0: tone = Self.bokehCool
                case 2, 5, 8: tone = Self.bokehAmber
                case 3, 7: tone = Self.bokehPeach
                default: tone = Self.bokehGold
                }
                let center = CGPoint(x: rect.midX, y: rect.midY)
                context.fill(
                    Path(ellipseIn: rect),
                    with: .radialGradient(
                        Gradient(stops: [
                            .init(color: tone.opacity(min(1, alpha * 1.25)), location: 0),
                            .init(color: tone.opacity(alpha * 0.75), location: 0.45),
                            .init(color: tone.opacity(0), location: 1)
                        ]),
                        center: center,
                        startRadius: 0,
                        endRadius: diameter / 2
                    )
                )

                if index.isMultiple(of: whiteSparkInterval) {
                    let spark = rect.insetBy(dx: diameter * 0.34, dy: diameter * 0.34)
                    context.fill(
                        Path(ellipseIn: spark),
                        with: .color(Color.white.opacity(min(0.92, alpha + 0.26)))
                    )
                }
            }
        }
    }
}

/// The quiet, deterministic reward that lives behind the physical jar.
///
/// Random rarity is deliberately absent from this state. Current projections
/// advance its value-facing progress from persisted study mass. The count-only
/// path remains available for old receipts and physical-compaction views.
struct JarLifetimeCoreState: Equatable, Sendable {
    let totalPebbleCount: Int
    let coreLevel: Int
    /// Optical diameter relative to the 150...190 pt stage. The first few
    /// efforts remain visibly smaller than a completed ×10 crystal, so the
    /// summary never overwhelms the real, touchable particle in front.
    let prismDiameterFactor: Double
    let visibleHaloRingCount: Int
    let litOrbitSlotCount: Int?
    let title: String
    let countLabel: String
    /// Current mass projections name the remaining duration to the next core.
    /// The compatibility path uses this same field for the next physical
    /// ten-to-one storage event from a legacy count projection.
    let nextFusionLabel: String?
    let progressLabel: String
    /// D7: the 一里塚 the orbit shows (◇ = `litOrbitSlotCount`, then 星 on a
    /// second ring, 冠 and ゾウ at its apex). Nil for a lower bound (its fold
    /// would not be the real one) and for the count-only compatibility path.
    var journeyMarkers: WeightJourney.MarkerFold? = nil
    /// The fixed dial presents the cumulative credited time separately from
    /// the physical gems. Nil keeps the count-only compatibility readout.
    var gaugeLabel: String? = nil
    /// The current time milestone, never an invented fraction during sync.
    var gaugeProgressFraction: Double? = nil

    /// Orbits drawn around the core: the stage's own (one, two from 250 kg,
    /// three from 25 t), and the 星 ring once the first 100 hours are in.
    var orbitCount: Int {
        let stageOrbits = JarLifetimeCoreBackdrop.orbitCount(level: coreLevel)
        guard let journeyMarkers, journeyMarkers.count >= WeightJourney.fold else { return stageOrbits }
        return max(stageOrbits, 2)
    }
}

enum JarLifetimeCorePresentation {
    static let orbitSlotCount = FusionHierarchyPresentation.fanIn

    /// Grams under their colours: a root crystal (its colour mix) or a
    /// loose gem (one colour).
    struct ColorContribution: Equatable, Sendable {
        let grams: Int
        let colorMix: [StratumColorFraction]

        init(grams: Int, colorMix: [StratumColorFraction]) {
            self.grams = grams
            self.colorMix = colorMix
        }

        init(grams: Int, hex: String) {
            self.init(grams: grams, colorMix: [StratumColorFraction(hex: hex, fraction: 1)])
        }
    }

    /// The lifetime core's colour weights: every root's grams split by its
    /// colour mix plus every loose gem's grams. Home, the Overview and the
    /// share cards all read the core's fan from here, so the same core is
    /// the same colours everywhere. Aggregate mixes are count-weighted, so
    /// the fan is "おおよそ", never a mass breakdown.
    static func colorWeights(_ contributions: [ColorContribution]) -> [String: Double] {
        var weights: [String: Double] = [:]
        for contribution in contributions {
            let grams = Double(max(0, contribution.grams))
            for share in contribution.colorMix {
                weights[share.hex, default: 0] += grams * max(0, share.fraction)
            }
        }
        return weights
    }

    /// The weights as shares, largest first (ties by hex).
    static func colorShares(weights: [String: Double]) -> [GemColorShare] {
        let total = weights.values.reduce(0, +)
        guard total > 0 else { return [] }
        return weights
            .sorted { lhs, rhs in
                if lhs.value == rhs.value { return lhs.key < rhs.key }
                return lhs.value > rhs.value
            }
            .map { GemColorShare(hex: $0.key, fraction: $0.value / total) }
    }

    static func colorShares(_ contributions: [ColorContribution]) -> [GemColorShare] {
        colorShares(weights: colorWeights(contributions))
    }

    /// Current projections materialize the optical core at 250 minutes / 2.5kg,
    /// independent of how many timer completions produced that mass. The
    /// count-only fallback preserves old physical-compaction presentations.
    static func shouldShowCore(
        totalPebbleCount: Int,
        totalGrams: Int? = nil
    ) -> Bool {
        if let totalGrams {
            return max(0, totalGrams) >= EffortProgressPolicy.firstMilestoneGrams
        }
        return max(0, totalPebbleCount) >= FusionHierarchyPresentation.fanIn
    }

    static func state(
        totalPebbleCount: Int,
        totalGrams: Int? = nil,
        projectionIsLowerBound: Bool,
        effortSnapshot suppliedEffortSnapshot: EffortProgressSnapshot? = nil
    ) -> JarLifetimeCoreState? {
        let count = max(0, totalPebbleCount)
        guard count > 0 else { return nil }

        let hierarchy = FusionHierarchyPresentation.snapshot(
            totalPebbleCount: count
        )
        let effortSnapshot = totalGrams.map { rawTotalGrams in
            let normalizedTotalGrams = max(0, rawTotalGrams)
            if let suppliedEffortSnapshot,
               suppliedEffortSnapshot.totalGrams == normalizedTotalGrams {
                return suppliedEffortSnapshot
            }
            return JarAccumulationPresencePresentation.effortSnapshot(
                totalGrams: normalizedTotalGrams
            )
        }
        let equivalentCount = totalGrams.map {
            max(
                1,
                Int(EffortProgressPolicy.standardUnitEquivalent(totalGrams: $0).rounded(.down))
            )
        } ?? count
        let level = EffortConstellationPresentation.coreLevel(
            totalPebbleCount: equivalentCount
        )

        guard !projectionIsLowerBound else {
            return JarLifetimeCoreState(
                totalPebbleCount: count,
                coreLevel: level,
                prismDiameterFactor: prismDiameterFactor(
                    totalPebbleCount: equivalentCount,
                    coreLevel: level
                ),
                visibleHaloRingCount: AggregatePresentation.ringCount(level: level),
                litOrbitSlotCount: nil,
                title: effortSnapshot == nil
                    ? (count < FusionHierarchyPresentation.fanIn ? seedTitle : coreTitle)
                    : coreTitle,
                countLabel: effortSnapshot.map {
                    String(
                        localized: "\(EffortProgressPresentation.formattedMass(grams: $0.totalGrams))以上",
                        table: "Progress",
                        comment: "A lower bound while the jar is re-counted; the argument is a mass such as 600g"
                    )
                } ?? compactParticleCount(count, isLowerBound: true),
                nextFusionLabel: nil,
                progressLabel: effortSnapshot == nil
                    ? String(localized: "結晶を整理中", table: "Progress", comment: "The crystals are being re-counted")
                    : String(localized: "時間の核を整理中", table: "Progress", comment: "The time core is being re-counted"),
                gaugeLabel: effortSnapshot.map {
                    String(
                        localized: "\(DurationPresentation.focusLabel(grams: $0.totalGrams))以上",
                        table: "Progress",
                        comment: "A lower bound while the jar is re-counted"
                    )
                }
            )
        }

        let horizon = hierarchy.homeFusionHorizon
        let immediateHorizon = hierarchy.nextFusionHorizon
        if let effortSnapshot {
            let journeyMarkers = WeightJourney.MarkerFold(
                count: effortSnapshot.totalGrams / WeightJourney.markerGrams
            )
            let reachedMilestone = effortSnapshot.progressFraction >= 1
                && effortSnapshot.displayedProgressGrams
                    == effortSnapshot.displayedTargetGrams
                && effortSnapshot.nextTargetGrams
                    > effortSnapshot.displayedTargetGrams
            return JarLifetimeCoreState(
                totalPebbleCount: count,
                coreLevel: level,
                prismDiameterFactor: prismDiameterFactor(
                    totalPebbleCount: equivalentCount,
                    coreLevel: level
                ),
                visibleHaloRingCount: AggregatePresentation.ringCount(level: level),
                // D7 (v1.3): the orbit's ◇ are the 一里塚 (one per 10 hours)
                // that fold into 星, 冠 and ゾウ, no longer a share of the way
                // to the next 10× core stage (D6: the core's shape shows that).
                litOrbitSlotCount: journeyMarkers.diamonds,
                title: coreTitle,
                countLabel: EffortProgressPresentation.formattedMass(
                    grams: effortSnapshot.totalGrams
                ),
                nextFusionLabel: reachedMilestone
                    ? String(
                        localized: "次の核：\(EffortProgressPresentation.formattedDuration(grams: effortSnapshot.nextTargetGrams))",
                        table: "Progress",
                        comment: "Time core just reached: the time the next core needs"
                    )
                    : String(
                        localized: "核まであと\(EffortProgressPresentation.formattedDuration(grams: effortSnapshot.remainingGrams))",
                        table: "Progress",
                        comment: "Time left until the next time core"
                    ),
                progressLabel: String(
                    localized: "時間 \(EffortProgressPresentation.formattedDuration(grams: effortSnapshot.displayedProgressGrams)) / \(EffortProgressPresentation.formattedDuration(grams: effortSnapshot.displayedTargetGrams))",
                    table: "Progress",
                    comment: "Time core card: focus time so far / time the core needs"
                ),
                journeyMarkers: journeyMarkers,
                gaugeLabel: DurationPresentation.focusLabel(grams: effortSnapshot.totalGrams),
                gaugeProgressFraction: effortSnapshot.progressFraction
            )
        }

        let nextFusionLabel: String
        if immediateHorizon.cascadingDestinationLevels.count > 1 {
            nextFusionLabel = FusionHierarchyText.cascade(
                remaining: immediateHorizon.remainingPebbleCount,
                levels: immediateHorizon.cascadingDestinationLevels.count
            )
        } else {
            nextFusionLabel = String(
                localized: "次の結晶まであと\(immediateHorizon.remainingPebbleCount)粒",
                table: "Progress",
                comment: "Time core card: gems left until the next crystal"
            )
        }
        return JarLifetimeCoreState(
            totalPebbleCount: count,
            coreLevel: level,
            prismDiameterFactor: prismDiameterFactor(
                totalPebbleCount: count,
                coreLevel: level
            ),
            visibleHaloRingCount: AggregatePresentation.ringCount(level: level),
            litOrbitSlotCount: min(
                max(0, horizon.sourceUnitCount),
                horizon.requiredSourceUnitCount
            ),
            title: count < FusionHierarchyPresentation.fanIn ? seedTitle : coreTitle,
            countLabel: compactParticleCount(count, isLowerBound: false),
            nextFusionLabel: nextFusionLabel,
            progressLabel: FusionHierarchyText.toward(
                AggregatePresentation.countLabel(horizon.destinationPebbleCount),
                horizon.sourceUnitCount,
                of: horizon.requiredSourceUnitCount
            ),
            gaugeProgressFraction: Double(horizon.sourceUnitCount)
                / Double(max(1, horizon.requiredSourceUnitCount))
        )
    }

    /// The name plate before the first crystal: 「結晶の芽」.
    private static var seedTitle: String {
        String(localized: "結晶の芽", table: "Progress", comment: "Name plate of the jar's core before the first crystal (fewer than 10 gems)")
    }

    /// The name plate of the jar's lifetime core: 「時間の核」.
    private static var coreTitle: String {
        String(localized: "時間の核", table: "Progress", comment: "Name plate of the jar's lifetime time core")
    }

    /// 「9粒」「35.1万粒」, or with 「以上」 while the jar is re-counted.
    /// English: "9 gems", "351K gems", "at least 351K gems".
    private static func compactParticleCount(_ count: Int, isLowerBound: Bool) -> String {
        guard count >= 1_000 else {
            return isLowerBound
                ? String(localized: "\(count)粒以上", table: "Progress", comment: "A lower bound of gems while the jar is re-counted")
                : CountText.gems(count)
        }
        let compact = String(AggregatePresentation.countLabel(count).dropFirst())
        return isLowerBound
            ? String(localized: "\(compact)粒以上", table: "Progress", comment: "A lower bound of gems while the jar is re-counted; the argument is a compact count such as 35.1万 (en 351K)")
            : String(localized: "\(compact)粒", table: "Progress", comment: "Gems as a compact count such as 35.1万 (en 351K); always 1,000 or more")
    }

    /// The input is a count only for legacy projections. Current callers pass
    /// completed 25-minute-equivalent units derived from grams. The optical
    /// core never becomes a physics body that can jam the bottle.
    private static func prismDiameterFactor(
        totalPebbleCount: Int,
        coreLevel: Int
    ) -> Double {
        let count = max(1, totalPebbleCount)
        if count < FusionHierarchyPresentation.fanIn {
            return 0.20 + Double(count - 1) * 0.004375
        }
        return min(0.51, 0.31 + Double(max(0, coreLevel - 1)) * 0.05)
    }
}

/// Where the time core, its orbit and its labels sit on the jar stage.
///
/// Pure geometry (stage coordinates, y down). The Home HUD's measured bottom
/// edge bounds the top. The orbit column (stone, rings, markers) is drawn
/// behind the scene, so it stays above the gem bed's top edge; the label
/// block is drawn in front of the scene, so it has to stay above the gem
/// bed and the resting gems under it. Round 12 (as in the reference image):
/// the labels hang right under the stone, in front of the orbit's lower
/// arc, so a wide orbit never pushes them down into the pile. Neither the
/// orbit nor its diamond markers can cross the HUD or the stone. When the
/// band is short (large text, a short stage, a tall bed) the extra orbits
/// close up first, then the orbit tightens toward the stone, then the stone
/// gives way a little so the markers stay, then the markers hide (the stone
/// may give way again so the ring stays), and last the orbit itself; a band
/// too short for even the bare stone shrinks it, and below that the core is
/// buried. With `minimumStoneDiameter` (Home, round 12) the stone never
/// gives way below that size: the core is the jar's protagonist, so its
/// markers and orbit yield first. The column sits at most
/// `maximumTopSlack` below the HUD (10 pt under the count pill), so a
/// growing pile meets empty glass before it meets the core.
struct JarLifetimeCoreLayout: Equatable {
    let centerY: CGFloat
    let orbitRadius: CGFloat
    let extraOrbitSpacing: CGFloat
    let showsOrbit: Bool
    let showsMarkers: Bool
    /// Highest and lowest drawn points of the stone, rings and markers.
    let columnTop: CGFloat
    let columnBottom: CGFloat
    /// Top of the label block (name plate and progress card).
    let labelTop: CGFloat
    /// Scale of the stone (and its halo) when even the bare stone does not
    /// fit the band: 1 normally, never below `minimumStoneScale`.
    var stoneScale: CGFloat = 1
    /// True when the column cannot fit even at `minimumStoneScale`: the
    /// core is buried, and its labels step behind the scene with it.
    var overflows = false

    /// Double-diamond orbit slot (outer square side).
    static let markerSize: CGFloat = 12
    static let hudGap: CGFloat = 10
    static let labelGap: CGFloat = 6
    /// Spare band height above the column, at most (the rest stays below
    /// the labels, between them and the gems).
    static let maximumTopSlack: CGFloat = 12
    /// Stone radius as a share of the core frame (the bake keeps a margin).
    static let stoneRadiusFactor: CGFloat = 0.46
    /// Without an overlaid HUD the column starts below the neck and 「瓶N杯」 pill.
    static let topFractionWithoutHUD: CGFloat = 0.16
    /// The stone shrinks to fit a band too short for it, down to this.
    static let minimumStoneScale: CGFloat = 0.65
    /// How far the stone may shrink to keep its orbit (and markers).
    static let orbitStoneScale: CGFloat = 0.72

    /// - Parameters:
    ///   - bottomLimit: lowest y of the orbit column (the gem bed's top).
    ///   - labelBottomLimit: lowest y of the label block; `nil` keeps the
    ///     labels above `bottomLimit` as well.
    ///   - minimumStoneDiameter: the drawn stone's smallest diameter; `nil`
    ///     keeps the former floors (0.72 for the orbit, 0.65 bare).
    static func resolve(
        stageHeight: CGFloat,
        core: CGFloat,
        orbitCount: Int,
        topClearance: CGFloat?,
        bottomLimit: CGFloat?,
        labelBottomLimit: CGFloat? = nil,
        labelHeight: CGFloat,
        minimumStoneDiameter: CGFloat? = nil
    ) -> JarLifetimeCoreLayout {
        let top = topClearance.map { $0 + hudGap } ?? stageHeight * topFractionWithoutHUD
        let bottom = min(bottomLimit ?? stageHeight - 16, stageHeight)
        let labelBottom = min(labelBottomLimit ?? bottom, stageHeight)
        let stone = core * stoneRadiusFactor
        // Round 12 (as in the reference): the labels hang right under the
        // stone, in front of the orbit's lower arc, instead of under the
        // whole orbit. From the column's top to the labels' end there must
        // be room for the upper half of the orbit, the stone's lower half
        // and the labels; the whole orbit only has to clear the bed.
        let labelReach = labelBottom - top - labelGap - max(0, labelHeight)
        // The stone's own floor, as a share of its nominal size.
        let stoneFloor = minimumStoneDiameter.map {
            min(1, max(minimumStoneScale, $0 / max(stone * 2, 1)))
        }
        let orbitFloor = stoneFloor ?? orbitStoneScale
        let bareFloor = stoneFloor ?? minimumStoneScale
        let rings = CGFloat(max(1, orbitCount) - 1)
        let markerHalf = markerSize / 2
        let nominalRadius = core * 1.075
        let nominalSpacing = core * 0.17

        func halfHeight(radius: CGFloat, spacing: CGFloat, markers: Bool) -> CGFloat {
            radius + rings * spacing + (markers ? markerHalf : 1)
        }

        struct Fit {
            var radius: CGFloat
            var spacing: CGFloat
            var markers: Bool
            var orbit: Bool
            var stoneScale: CGFloat
            var overflows: Bool
        }

        /// The orbit and stone for a column of `columnBudget` (the orbit's
        /// full height).
        func fit(columnBudget: CGFloat) -> Fit {
            var radius = nominalRadius
            var spacing = nominalSpacing
            var markers = true
            var orbit = true
            var stoneScale: CGFloat = 1
            if 2 * halfHeight(radius: radius, spacing: spacing, markers: true) > columnBudget {
                // 1. Close up the extra orbits, 2. tighten the main orbit
                // while its markers stay clear of the stone.
                spacing = min(nominalSpacing, 5)
                radius = min(nominalRadius, columnBudget / 2 - markerHalf - rings * spacing)
                if radius < stone + markerHalf + 3 {
                    // 2b. The stone gives way a little (down to its floor)
                    // so the progress markers stay.
                    let fitting = (radius - markerHalf - 3) / max(stone, 1)
                    if fitting >= orbitFloor {
                        stoneScale = min(1, fitting)
                    } else {
                        // 3. Hide the markers at the same radius (the ring
                        // and its lit arc remain), so the orbit never jumps
                        // outward.
                        markers = false
                        let ringFitting = (radius - 3) / max(stone, 1)
                        if ringFitting >= 1 {
                            stoneScale = 1
                        } else if ringFitting >= orbitFloor {
                            stoneScale = ringFitting
                        } else {
                            // 4. No room for any orbit: the stone alone.
                            orbit = false
                            stoneScale = 1
                        }
                    }
                }
            }
            // 5. Not even the bare stone fits: it shrinks to the band (never
            // below its floor); below that the core is buried.
            let bareBudget = min(bottom - top, labelReach)
            var overflows = false
            if !orbit, 2 * stone > bareBudget {
                let fitting = bareBudget / max(2 * stone, 1)
                stoneScale = max(bareFloor, fitting)
                overflows = fitting < bareFloor
            }
            return Fit(radius: radius, spacing: spacing, markers: markers, orbit: orbit, stoneScale: stoneScale, overflows: overflows)
        }

        func half(of fit: Fit) -> CGFloat {
            fit.orbit ? halfHeight(radius: fit.radius, spacing: fit.spacing, markers: fit.markers) : stone * fit.stoneScale
        }

        // The orbit must clear the bed; its upper half, the stone's lower
        // half and the labels must fit above the labels' limit. A stone that
        // gave way leaves the orbit a little more room: one more pass with
        // it, kept only when it still fits.
        var chosen = fit(columnBudget: min(bottom - top, 2 * (labelReach - stone)))
        if chosen.stoneScale < 1 {
            let retry = fit(columnBudget: min(bottom - top, 2 * (labelReach - stone * chosen.stoneScale)))
            let retryHalf = half(of: retry)
            if !retry.overflows,
               retryHalf + stone * retry.stoneScale <= labelReach + 0.01,
               2 * retryHalf <= bottom - top + 0.01,
               retry.orbit || !chosen.orbit {
                chosen = retry
            }
        }
        let radius = chosen.radius
        let spacing = chosen.spacing
        let markers = chosen.markers
        let orbit = chosen.orbit
        let stoneScale = chosen.stoneScale
        let overflows = chosen.overflows
        let shownStone = stone * stoneScale
        let columnHalf = half(of: chosen)
        let effectiveBudget = orbit
            ? min(bottom - top, 2 * (labelReach - shownStone))
            : min(bottom - top, labelReach)
        let slack = max(0, effectiveBudget - 2 * columnHalf)
        let columnTop = top + min(slack / 2, maximumTopSlack)
        let centerY = columnTop + columnHalf
        return JarLifetimeCoreLayout(
            centerY: centerY,
            orbitRadius: orbit ? radius : 0,
            extraOrbitSpacing: orbit ? spacing : 0,
            showsOrbit: orbit,
            showsMarkers: orbit && markers,
            columnTop: columnTop,
            columnBottom: centerY + columnHalf,
            labelTop: centerY + shownStone + labelGap,
            stoneScale: stoneScale,
            overflows: overflows
        )
    }
}

/// A short Home jar can have a settled gem covering the whole dial. Use a
/// free side of the same glass only in that compact, HUD-inside layout.
/// The owner waits for a stable candidate and retains it, so moving gems
/// never make the instrument chase them across the bottle.
enum JarLifetimeGaugePlacement {
    static func dock(
        stageSize: CGSize,
        topClearance: CGFloat?,
        bottomLimit: CGFloat,
        core: JarHUDScrimPolicy.Body,
        settledBodies: [JarHUDScrimPolicy.Body],
        retained: JarHUDScrimPolicy.Body? = nil
    ) -> JarHUDScrimPolicy.Body? {
        guard let topClearance,
              stageSize.height < 380,
              stageSize.width > 0,
              core.radius > 0
        else { return nil }
        let coversReadout = settledBodies.contains { body in
            hypot(body.center.x - core.center.x, body.center.y - core.center.y)
                < body.radius + core.radius * 0.35
        }
        guard retained != nil || coversReadout else { return nil }
        let interior = JarScene.interiorRect(sceneSize: stageSize)
        // A 320 pt jar can leave the 64 pt dial just grazing a floor gem.
        // The one smaller size also sits 4 pt higher, opening that gap.
        let radii = retained.map { [$0.radius] }
            ?? [min(core.radius, 32), min(core.radius, 28)]
        for radius in radii {
            let leftX = interior.minX + radius + 8
            let rightX = interior.maxX - radius - 8
            let centerY = topClearance + radius + 6
            guard leftX < rightX, centerY + radius <= bottomLimit else { continue }
            func candidate(x: CGFloat) -> JarHUDScrimPolicy.Body {
                .init(center: CGPoint(x: x, y: centerY), radius: radius)
            }
            if let retained {
                // Keep both side and size through a shake, tilt or new
                // falling gem. A stage resize clears the retained choice.
                return candidate(x: retained.center.x < stageSize.width / 2 ? leftX : rightX)
            }
            if let clear = [leftX, rightX].map(candidate).first(where: { dock in
                settledBodies.allSatisfy { body in
                    hypot(body.center.x - dock.center.x, body.center.y - dock.center.y)
                        >= body.radius + dock.radius + 6
                }
            }) {
                return clear
            }
        }
        return nil
    }
}

/// Lowest stage y (SwiftUI, y down) of the time core's label block, which
/// is drawn in front of the scene. The block never covers the gem bed (its
/// chips would show through the card and dim 11 pt text) nor the resting
/// gems under it:
/// - `floor`: one floor row of gems above the floor (25-minute gems at the
///   jar's largest scale, so a young jar's first row fits under the
///   labels), and 6 pt above the bed's top edge, whichever is higher on
///   screen;
/// - `abovePile`: also 6 pt above the highest settled body under the
///   labels (`JarScene.settledPileTop`, 0 when that span is clear).
struct JarLifetimeCoreLabelLimits: Equatable {
    let floor: CGFloat
    let abovePile: CGFloat

    static let clearance: CGFloat = 6
    /// One row of 25-minute gems at the largest jar scale (D4).
    static let floorRowHeight: CGFloat = Constants.Jar.measuredRadius * 2 * JarScalePolicy.maximumScale

    static func resolve(
        stageHeight: CGFloat,
        floorY: CGFloat,
        bedTop: CGFloat,
        pileTop: CGFloat
    ) -> JarLifetimeCoreLabelLimits {
        let floorRow = stageHeight - floorY - floorRowHeight - 7
        let floor = min(floorRow, bedTop - clearance)
        let pile = pileTop > 0 ? stageHeight - pileTop - clearance : floor
        return JarLifetimeCoreLabelLimits(floor: floor, abovePile: min(floor, pile))
    }
}

/// The time summary is a fixed relief on the rear wall, distinct from the
/// physical gems. Home and exported snapshots share its light and mount.
enum JarCoreReliefAppearance {
    static let haloScale: CGFloat = 0.62
    static let vesselGlowScale: CGFloat = 0.70
    static let mountDiameterRatio: CGFloat = 1.14
    static let engravingDiameterRatio: CGFloat = 1.06
    static let mountFillAlpha: CGFloat = 0.14
    static let mountStrokeAlpha: CGFloat = 0.48
    static let engravingAlpha: CGFloat = 0.18
    static let mountLineWidth: CGFloat = 0.8
    static let copperHex = "#D9967A"

    static func drawMount(diameter: CGFloat, center: CGPoint, in context: CGContext) {
        func rect(_ ratio: CGFloat) -> CGRect {
            let side = diameter * ratio
            return CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        }
        context.saveGState()
        context.setFillColor(GemColor(hex: Constants.Color.inkRaised).withAlpha(mountFillAlpha).cgColor)
        context.fillEllipse(in: rect(mountDiameterRatio))
        context.setStrokeColor(GemColor(hex: copperHex).withAlpha(mountStrokeAlpha).cgColor)
        context.setLineWidth(mountLineWidth)
        context.strokeEllipse(in: rect(mountDiameterRatio))
        context.setStrokeColor(UIColor.white.withAlphaComponent(engravingAlpha).cgColor)
        context.setLineWidth(mountLineWidth * 0.75)
        context.strokeEllipse(in: rect(engravingDiameterRatio))
        context.restoreGState()
    }
}

private struct JarCoreReliefMount: View {
    let diameter: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            Circle()
                .fill(Color(hex: Constants.Color.inkRaised).opacity(reduceTransparency ? 0.26 : Double(JarCoreReliefAppearance.mountFillAlpha)))
                .overlay {
                    Circle()
                        .stroke(
                            Color(hex: JarCoreReliefAppearance.copperHex).opacity(contrast == .increased ? 0.75 : Double(JarCoreReliefAppearance.mountStrokeAlpha)),
                            lineWidth: JarCoreReliefAppearance.mountLineWidth
                        )
                }
                .frame(width: diameter * JarCoreReliefAppearance.mountDiameterRatio, height: diameter * JarCoreReliefAppearance.mountDiameterRatio)
            Circle()
                .stroke(Color.white.opacity(Double(JarCoreReliefAppearance.engravingAlpha)), lineWidth: JarCoreReliefAppearance.mountLineWidth * 0.75)
                .frame(width: diameter * JarCoreReliefAppearance.engravingDiameterRatio, height: diameter * JarCoreReliefAppearance.engravingDiameterRatio)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// A noninteractive rear-wall summary behind the SpriteKit bottle. The
/// physical gems remain touchable in front and may obscure the relief.
/// A flat instrument face, rather than another faceted gem, keeps its
/// cumulative readout distinct even when a physical stone passes over it.
struct JarLifetimeCoreBackdrop: View {
    let state: JarLifetimeCoreState
    let colorHex: String
    var colorShares: [GemColorShare] = []
    /// A prior exact total may stay visible while its projection is being
    /// verified; the ring waits for verification without qualifying the total.
    var showsGaugeProgress = true
    /// Measured bottom edge of an overlaid HUD at the top of the stage
    /// (Home); the orbit column stays below it.
    var topClearance: CGFloat?
    /// Stage y the orbit column stays above: the gem bed's top edge, which
    /// the scene draws in front of this layer.
    var bottomLimit: CGFloat?
    /// Stage y the label block (`JarLifetimeCoreLabels`, drawn in front of
    /// the scene) stays above; `nil` keeps it above `bottomLimit`.
    var labelBottomLimit: CGFloat?
    /// Measured height of the label block.
    var labelHeight: CGFloat = JarLifetimeCoreBackdrop.estimatedLabelHeight
    /// 演出の強さ as the jar resolved it (its Reduce Motion includes the
    /// test override); nil resolves it here.
    var effectsInEffect: JarEffectsIntensity?
    var gaugeDock: JarHUDScrimPolicy.Body?

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    /// UI tests force Reduce Motion through this seam (as Home and the jar do).
    @Environment(\.pomogemReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @AppStorage(JarEffectsIntensity.defaultsKey) private var effectsIntensity: JarEffectsIntensity = .standard

    /// 演出の強さ in effect (D17): Reduce Motion implies 控えめ.
    private var effects: JarEffectsIntensity {
        effectsInEffect ?? .resolved(preference: effectsIntensity, reduceMotion: reduceMotion)
    }

    /// Name plate + two-line card before the first measurement.
    static let estimatedLabelHeight: CGFloat = 56

    /// Rose-gold orbit tone (#D9967A) from the reference mood (not a reward colour).
    static let orbitCopper = Color(red: 0.851, green: 0.588, blue: 0.478)

    private var shares: [GemColorShare] {
        GemArtwork.quantizedCoreShares(
            colorShares.isEmpty ? [GemColorShare(hex: colorHex, fraction: 1)] : colorShares
        )
    }

    /// Core diameter as a share of the jar width: 0.24 at birth, 0.25 at the
    /// second stage, 0.26 from the third; never above 96 pt (EA: the core
    /// never covers the bodies that really move).
    static func coreDiameter(jarWidth: CGFloat, level: Int) -> CGFloat {
        let factor: CGFloat = level >= 3 ? 0.26 : (level == 2 ? 0.25 : 0.24)
        return min(96, max(1, jarWidth) * factor)
    }

    /// The drawn stone's smallest diameter on Home (round 12): 1.25 × a
    /// 25-minute gem at the jar's largest scale or 0.21 of the jar width,
    /// whichever is larger, never above 0.24 of the jar width. About 78 pt
    /// on an iPhone 17 Pro and 72 pt on a 12 mini, so the core always reads
    /// larger than the loose gems around it.
    static func minimumStoneDiameter(jarWidth: CGFloat) -> CGFloat {
        let width = max(1, jarWidth)
        let looseGem = Constants.Jar.measuredRadius * 2 * JarScalePolicy.maximumScale
        return min(width * 0.24, max(looseGem * 1.25, width * 0.21))
    }

    /// Orbits drawn around the core: one at birth, two from 250 kg (level
    /// 3), three from 25 t (level 5).
    static func orbitCount(level: Int) -> Int {
        level >= 5 ? 3 : (level >= 3 ? 2 : 1)
    }

    var body: some View {
        GeometryReader { proxy in
            let jarWidth = Constants.Jar.outerWidth(for: proxy.size.width)
            let core = Self.coreDiameter(jarWidth: jarWidth, level: state.coreLevel)
            let orbitCount = state.orbitCount
            let layout = JarLifetimeCoreLayout.resolve(
                stageHeight: proxy.size.height,
                core: core,
                orbitCount: orbitCount,
                topClearance: topClearance,
                bottomLimit: bottomLimit,
                labelBottomLimit: labelBottomLimit,
                labelHeight: labelHeight,
                minimumStoneDiameter: Self.minimumStoneDiameter(jarWidth: jarWidth)
            )
            let orbitDiameter = layout.orbitRadius * 2
            // Reuse the existing clearance and scaling rules, with a flat
            // dial occupying exactly the old core's reserved visible radius.
            let dial = core * layout.stoneScale
            let quantized = shares
            let halo = Double(effects.haloScale * JarCoreReliefAppearance.haloScale)

            ZStack {
                Group {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Self.orbitCopper.opacity(0.08 * halo), .clear],
                                center: .center,
                                startRadius: dial * 0.35,
                                endRadius: dial * 0.75
                            )
                        )
                        .frame(width: dial * 1.5, height: dial * 1.5)

                    if layout.showsOrbit {
                        ForEach(1 ..< orbitCount, id: \.self) { index in
                            let diameter = orbitDiameter + CGFloat(index) * layout.extraOrbitSpacing * 2
                            Circle()
                                .stroke(
                                    Self.orbitCopper.opacity(colorSchemeContrast == .increased ? 0.62 : 0.30),
                                    style: StrokeStyle(lineWidth: 0.8, dash: [2, 6])
                                )
                                .frame(width: diameter, height: diameter)
                        }

                        orbit(diameter: orbitDiameter, shares: quantized, showsMarkers: layout.showsMarkers)

                        if layout.showsMarkers, orbitCount >= 2, let journey = state.journeyMarkers {
                            journeyMarks(
                                journey,
                                radius: layout.orbitRadius + layout.extraOrbitSpacing,
                                shares: quantized
                            )
                        }
                    }
                }
                .opacity(gaugeDock == nil ? 1 : 0)

                JarLifetimeGauge(
                    label: state.gaugeLabel ?? state.countLabel,
                    progressFraction: showsGaugeProgress ? state.gaugeProgressFraction : nil,
                    shares: quantized
                )
                .frame(
                    width: gaugeDock.map { $0.radius * 2 } ?? dial * JarLifetimeCoreLayout.stoneRadiusFactor * 2,
                    height: gaugeDock.map { $0.radius * 2 } ?? dial * JarLifetimeCoreLayout.stoneRadiusFactor * 2
                )
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .position(gaugeDock?.center ?? CGPoint(x: proxy.size.width / 2, y: layout.centerY))
        }
        // Reduce Transparency must make the summary more solid, not fainter.
        .opacity(reduceTransparency ? 1 : 0.96)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// Copper dashed orbit (α0.55, 1 pt, [3, 5]) with double-diamond slots
    /// (outer 12 pt, inner 5 pt). Lit slots take the share colour of their
    /// position and a white rim; the lit arc is drawn solid. Without room
    /// for the markers the ring and its lit arc still show the progress.
    private func orbit(diameter: CGFloat, shares: [GemColorShare], showsMarkers: Bool) -> some View {
        let lit = state.litOrbitSlotCount
        let slotCount = JarLifetimeCorePresentation.orbitSlotCount
        let radius = diameter / 2
        let litFraction = CGFloat(min(max(lit ?? 0, 0), slotCount)) / CGFloat(max(slotCount, 1))
        return ZStack {
            Circle()
                .stroke(
                    Self.orbitCopper.opacity(colorSchemeContrast == .increased ? 0.85 : 0.55),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 5])
                )
                .frame(width: diameter, height: diameter)
            if litFraction > 0 {
                Circle()
                    .trim(from: 0, to: max(0, litFraction - 0.5 / CGFloat(slotCount)))
                    .stroke(Self.orbitCopper.opacity(0.8), style: StrokeStyle(lineWidth: 1, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: diameter, height: diameter)
            }
            if showsMarkers {
                ForEach(0 ..< slotCount, id: \.self) { index in
                    let angle = Angle.degrees(-90 + Double(index) * 360 / Double(max(slotCount, 1)))
                    let isLit = lit.map { index < $0 } ?? false
                    let slotColor = Color(hex: Self.shareColorHex(
                        shares: shares,
                        position: (Double(index) + 0.5) / Double(max(slotCount, 1))
                    ))
                    // Lit slots keep the full double diamond; the waiting
                    // ones recede (outer 8 pt, α0.25) so the ring reads as
                    // progress, not as a dial of equal marks. Meaning and
                    // count are unchanged (`litOrbitSlotCount`).
                    let increased = colorSchemeContrast == .increased
                    let outer: CGFloat = isLit || increased ? 12 : 8
                    ZStack {
                        DiamondSlot()
                            .fill(PomoGemTheme.background.opacity(isLit ? 0.55 : 0.30))
                            .frame(width: outer, height: outer)
                        DiamondSlot()
                            .stroke(
                                isLit
                                    ? Color.white.opacity(0.85)
                                    : Self.orbitCopper.opacity(increased ? 0.95 : 0.25),
                                lineWidth: increased ? 1.3 : 1
                            )
                            .frame(width: outer, height: outer)
                        DiamondSlot()
                            .fill(isLit ? slotColor : Self.orbitCopper.opacity(increased ? 0.30 : 0.16))
                            .overlay {
                                DiamondSlot()
                                    .stroke(
                                        isLit ? Color.white.opacity(0.9) : Self.orbitCopper.opacity(increased ? 0.6 : 0.25),
                                        lineWidth: 0.6
                                    )
                            }
                            .frame(width: isLit || increased ? 5 : 3.5, height: isLit || increased ? 5 : 3.5)
                    }
                    .shadow(color: isLit ? slotColor.opacity(0.85) : .clear, radius: isLit ? 5 : 0)
                    .frame(width: JarLifetimeCoreLayout.markerSize, height: JarLifetimeCoreLayout.markerSize)
                    .offset(
                        x: CGFloat(cos(angle.radians)) * radius,
                        y: CGFloat(sin(angle.radians)) * radius
                    )
                }
            }
        }
        // §5.6 小: a ◇ reached by the gem that just landed lights in place
        // (the count follows the landed readout), without a flash.
        .animation(reduceMotion ? nil : .easeOut(duration: 0.6), value: lit)
    }

    /// D7 (§5.2): 星 on the second ring, one per 100 hours (0–9), between
    /// the ◇ angles so the two rings never touch; and at the ring's apex a
    /// small copper clasp engraved with 冠 (1,000 hours) and ゾウ (10,000
    /// hours), with a count from two on. Lit 星 take the fan's colour and a
    /// white rim like a lit ◇; waiting ones are faint copper points. All of
    /// it stays inside the column the layout reserves (ring + half a
    /// marker), so it never reaches the HUD or the pile.
    private func journeyMarks(
        _ journey: WeightJourney.MarkerFold,
        radius: CGFloat,
        shares: [GemColorShare]
    ) -> some View {
        let increased = colorSchemeContrast == .increased
        let slotCount = WeightJourney.fold
        return ZStack {
            ForEach(0 ..< slotCount, id: \.self) { index in
                let angle = Angle.degrees(-90 + (Double(index) + 0.5) * 360 / Double(max(slotCount, 1)))
                let isLit = index < journey.stars
                let slotColor = Color(hex: Self.shareColorHex(
                    shares: shares,
                    position: (Double(index) + 0.5) / Double(max(slotCount, 1))
                ))
                Group {
                    if isLit {
                        JourneyStarShape()
                            .fill(slotColor)
                            .overlay {
                                JourneyStarShape()
                                    .stroke(Color.white.opacity(0.9), lineWidth: 0.6)
                            }
                            .frame(width: 10, height: 10)
                            .shadow(color: slotColor.opacity(0.85), radius: 4)
                    } else {
                        Circle()
                            .fill(Self.orbitCopper.opacity(increased ? 0.7 : 0.30))
                            .frame(width: increased ? 3.5 : 2.5, height: increased ? 3.5 : 2.5)
                    }
                }
                .frame(width: JarLifetimeCoreLayout.markerSize, height: JarLifetimeCoreLayout.markerSize)
                .offset(
                    x: CGFloat(cos(angle.radians)) * radius,
                    y: CGFloat(sin(angle.radians)) * radius
                )
            }
            if journey.crowns > 0 || journey.elephants > 0 {
                JourneyApexClasp(crowns: journey.crowns, elephants: journey.elephants, increased: increased)
                    .offset(y: -radius - 1)
            }
        }
    }

    /// The share colour at a clockwise position (0…1) of the 20-slot fan.
    static func shareColorHex(shares: [GemColorShare], position: Double) -> String {
        var cursor = 0.0
        for share in shares {
            cursor += share.fraction
            if position < cursor { return share.hex }
        }
        return shares.last?.hex ?? Constants.Color.textMute
    }
}

/// The time core's name plate and progress card. Normally drawn in front of
/// the SpriteKit scene (like the Home HUD), so the gem bed cannot hide them;
/// when a settled pile reaches them the owner draws them behind the scene
/// instead, as the core itself is buried. Placed by the same
/// `JarLifetimeCoreLayout` as the core: directly under the orbit column,
/// never inside it.
/// Measured label block of the time core (`JarLifetimeCoreLabels`).
struct JarLifetimeCoreLabelMetrics: Equatable {
    /// The whole block, second line included.
    var size: CGSize
    /// Height the progress card's second line adds (with its spacing).
    var secondLine: CGFloat
    /// Size of the name plate alone (「時間の核」): what shows when the pile
    /// leaves room for the plate but not for the progress card
    /// (`JarLifetimeCoreLabelFit`, round 12).
    var namePlate: CGFloat = 20
    var namePlateWidth: CGFloat = 72

    static let estimated = JarLifetimeCoreLabelMetrics(
        size: CGSize(width: 220, height: JarLifetimeCoreBackdrop.estimatedLabelHeight),
        secondLine: 12,
        namePlate: 20,
        namePlateWidth: 72
    )
}

/// How much of the time core's label block Home draws in front of the
/// scene. The block never sits behind the gem bed or the settled gems, on
/// the full stage or on one the completion card has shortened: all of it
/// when it fits above them; without the progress card's second line
/// (「核まであと…」) when only that line would reach the pile; the name
/// plate alone (round 12: the core is never buried now, so it keeps its
/// name) when only the plate fits; and nothing when even the plate would
/// reach the pile (VoiceOver still reads the jar as a whole).
enum JarLifetimeCoreLabelFit: Equatable {
    case full
    case withoutSecondLine
    case nameOnly
    case hidden

    /// - Parameters:
    ///   - fullHeight: the block with its second line.
    ///   - secondLineHeight: what that line adds (0 without one).
    ///   - nameHeight: the name plate alone (0 skips the name-only step).
    ///   - abovePileLimit: lowest y the block may reach (above the bed and
    ///     the settled gems under it).
    ///   - nameAbovePileLimit: the same for the narrower name plate (the
    ///     gems under it alone); nil uses `abovePileLimit`.
    ///   - layout: the shared core layout for a block of a given height.
    static func resolve(
        fullHeight: CGFloat,
        secondLineHeight: CGFloat,
        nameHeight: CGFloat = 0,
        abovePileLimit: CGFloat,
        nameAbovePileLimit: CGFloat? = nil,
        layout: (CGFloat) -> JarLifetimeCoreLayout
    ) -> JarLifetimeCoreLabelFit {
        func fits(_ height: CGFloat, limit: CGFloat = abovePileLimit) -> Bool {
            let resolved = layout(height)
            return !resolved.overflows && resolved.labelTop + height <= limit + 0.5
        }
        if fits(fullHeight) { return .full }
        if secondLineHeight > 0, fits(max(0, fullHeight - secondLineHeight)) { return .withoutSecondLine }
        if nameHeight > 0, nameHeight < fullHeight,
           fits(nameHeight, limit: max(abovePileLimit, nameAbovePileLimit ?? abovePileLimit)) {
            return .nameOnly
        }
        return .hidden
    }

    /// Height of the block as drawn with this fit.
    func labelHeight(full: CGFloat, secondLine: CGFloat, name: CGFloat = 0) -> CGFloat {
        switch self {
        case .full, .hidden: full
        case .withoutSecondLine: max(0, full - max(0, secondLine))
        case .nameOnly: max(0, name)
        }
    }
}

struct JarLifetimeCoreLabels: View {
    let state: JarLifetimeCoreState
    var topClearance: CGFloat?
    var bottomLimit: CGFloat?
    var labelBottomLimit: CGFloat?
    /// How much of the block shows (`JarLifetimeCoreLabelFit`; `.hidden`
    /// lays out like `.full`).
    var fit: JarLifetimeCoreLabelFit = .full
    /// Home names the core only; its dial shows cumulative time and progress
    /// to the next stage. Other jars keep the detailed progress card.
    var showsProgressCard = true
    /// Whether this copy reports `metrics`. The owner keeps one whole copy
    /// at opacity 0 that measures, so a shorter fit never changes them.
    var measures = true
    /// Measured size of the whole block with its second line (the height
    /// feeds the layout, the width tells the owner which part of the pile
    /// could cover it), the height that line adds and the name plate's.
    /// Reported the same whatever shows, so the fit never flips back and
    /// forth.
    @Binding var metrics: JarLifetimeCoreLabelMetrics

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    /// Dynamic Type factor for the small label text, capped at 1.3 so the
    /// block stays inside the jar (larger sizes fold the orbit first).
    @ScaledMetric(relativeTo: .caption2) private var dynamicTextScale: CGFloat = 1

    private var textScale: CGFloat { min(max(dynamicTextScale, 1), 1.3) }

    /// The layout the core and its labels share on a stage of `stageSize`.
    static func layout(
        stageSize: CGSize,
        state: JarLifetimeCoreState,
        topClearance: CGFloat?,
        bottomLimit: CGFloat?,
        labelBottomLimit: CGFloat?,
        labelHeight: CGFloat
    ) -> JarLifetimeCoreLayout {
        let jarWidth = Constants.Jar.outerWidth(for: stageSize.width)
        return JarLifetimeCoreLayout.resolve(
            stageHeight: stageSize.height,
            core: JarLifetimeCoreBackdrop.coreDiameter(jarWidth: jarWidth, level: state.coreLevel),
            orbitCount: state.orbitCount,
            topClearance: topClearance,
            bottomLimit: bottomLimit,
            labelBottomLimit: labelBottomLimit,
            labelHeight: labelHeight,
            minimumStoneDiameter: JarLifetimeCoreBackdrop.minimumStoneDiameter(jarWidth: jarWidth)
        )
    }

    var body: some View {
        GeometryReader { proxy in
            // The whole block's height places the column (the core behind
            // uses the same), so whatever of the block shows never moves it.
            let layout = Self.layout(
                stageSize: proxy.size,
                state: state,
                topClearance: topClearance,
                bottomLimit: bottomLimit,
                labelBottomLimit: labelBottomLimit,
                labelHeight: metrics.size.height
            )
            labels
                .onGeometryChange(for: CGSize.self) { geometry in
                    geometry.size
                } action: { size in
                    guard measures, fit == .full || fit == .hidden else { return }
                    metrics.size = size
                }
                .position(x: proxy.size.width / 2, y: layout.labelTop + shownHeight / 2)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }

    /// Height of the block as drawn now.
    private var shownHeight: CGFloat {
        fit.labelHeight(
            full: metrics.size.height,
            secondLine: state.nextFusionLabel == nil || !showsProgressCard ? 0 : metrics.secondLine,
            name: metrics.namePlate
        )
    }

    private var showsProgress: Bool { showsProgressCard && fit != .nameOnly }
    private var showsSecondLine: Bool { fit == .full || fit == .hidden }

    private var labels: some View {
        VStack(spacing: 4) {
            Text(state.title)
                .font(.system(size: 11 * textScale, weight: .bold, design: .rounded))
                .tracking(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    PomoGemTheme.raised.opacity(
                        reduceTransparency || colorSchemeContrast == .increased ? 0.98 : 0.94
                    ),
                    in: Capsule()
                )
                .overlay {
                    Capsule()
                        .stroke(
                            .white.opacity(colorSchemeContrast == .increased ? 0.72 : 0.20),
                            lineWidth: colorSchemeContrast == .increased ? 1.2 : 0.7
                        )
                }
                .onGeometryChange(for: CGSize.self) { geometry in
                    geometry.size
                } action: { size in
                    guard measures else { return }
                    metrics.namePlate = size.height
                    metrics.namePlateWidth = size.width
                }

            if showsProgress {
                VStack(spacing: 1) {
                    Text(state.progressLabel)
                        .font(.system(size: 9.5 * textScale, weight: .bold, design: .rounded))
                        .monospacedDigit()
                    if let nextFusionLabel = state.nextFusionLabel, showsSecondLine {
                        Text(nextFusionLabel)
                            .font(.system(size: 8.5 * textScale, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(0.66))
                            .onGeometryChange(for: CGFloat.self) { geometry in
                                geometry.size.height
                            } action: { height in
                                // The line plus the stack's 1 pt spacing.
                                if measures { metrics.secondLine = height + 1 }
                            }
                    }
                }
                .lineLimit(1)
                .foregroundStyle(.white.opacity(0.80))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    PomoGemTheme.raised.opacity(reduceTransparency || colorSchemeContrast == .increased ? 0.98 : 0.94),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
        }
        .fixedSize()
    }
}

/// The one compressed lifetime core, drawn as a radial brilliant. Facets
/// are baked once by `GemArtwork` (Core Graphics) at a fixed size and cached
/// per (quantised shares, level, display scale); SwiftUI only scales the
/// image, so an animated frame never re-renders on the main thread.
private struct LifetimeCorePrism: View {
    let colorShares: [GemColorShare]
    let level: Int

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    init(colorShares: [GemColorShare], level: Int) {
        self.colorShares = colorShares
        self.level = level
    }

    var body: some View {
        let shares = colorShares
        let level = level
        let scale = displayScale
        // Differentiate Without Color: each theme arc carries its mark.
        let marks = GemThemeMark.isEnabled(environment: differentiateWithoutColor)
        HeroArtworkImage(key: GemArtwork.coreImageKey(shares: shares, level: level, scale: scale, themeMarks: marks)) {
            GemArtwork.coreImage(shares: shares, level: level, scale: scale, themeMarks: marks)
        }
    }
}

/// A baked core or vessel image. A cached bake shows at once; a miss bakes
/// off the main thread (576 px of gradients) while the previous image, if
/// any, stays on screen, so a new share fan or level never stalls a frame.
struct HeroArtworkImage: View {
    let key: String
    let bake: @Sendable () -> UIImage

    @State private var baked: UIImage?

    var body: some View {
        Group {
            if let image = GemArtwork.cachedHeroImage(key: key) ?? baked {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .antialiased(true)
                    .aspectRatio(1, contentMode: .fit)
            } else {
                Color.clear
            }
        }
        .accessibilityHidden(true)
        .task(id: key) {
            if let cached = GemArtwork.cachedHeroImage(key: key) {
                baked = cached
                return
            }
            let bake = bake
            baked = await Task.detached(priority: .userInitiated) { bake() }.value
        }
    }
}

/// The same fixed dial before the first time milestone. Its ring advances
/// with credited time, so it never resembles an extra loose gem.
struct JarLifetimeCoreVessel: View {
    let totalGrams: Int
    /// An incomplete projection qualifies the cumulative readout. During
    /// verification an earlier exact total stays exact, but the ring waits.
    var projectionIsLowerBound = false
    var projectionIsUnverified = false
    var topClearance: CGFloat?
    var bottomLimit: CGFloat?
    var labelBottomLimit: CGFloat?
    var effectsInEffect: JarEffectsIntensity?
    var gaugeDock: JarHUDScrimPolicy.Body?

    var body: some View {
        GeometryReader { proxy in
            let jarWidth = Constants.Jar.outerWidth(for: proxy.size.width)
            let core = JarLifetimeCoreBackdrop.coreDiameter(jarWidth: jarWidth, level: 1)
            let layout = JarLifetimeCoreLayout.resolve(
                stageHeight: proxy.size.height,
                core: core,
                orbitCount: 1,
                topClearance: topClearance,
                bottomLimit: bottomLimit,
                labelBottomLimit: labelBottomLimit,
                labelHeight: JarLifetimeCoreBackdrop.estimatedLabelHeight,
                minimumStoneDiameter: JarLifetimeCoreBackdrop.minimumStoneDiameter(jarWidth: jarWidth)
            )
            let diameter = gaugeDock.map { $0.radius * 2 }
                ?? core * layout.stoneScale * JarLifetimeCoreLayout.stoneRadiusFactor * 2
            let duration = DurationPresentation.focusLabel(grams: totalGrams)
            JarLifetimeGauge(
                label: projectionIsLowerBound
                    ? String(
                        localized: "\(duration)以上",
                        table: "Progress",
                        comment: "A lower bound while the jar is re-counted"
                    )
                    : duration,
                progressFraction: projectionIsLowerBound || projectionIsUnverified
                    ? nil
                    : Double(max(0, totalGrams)) / Double(EffortProgressPolicy.firstMilestoneGrams),
                shares: []
            )
            .frame(width: diameter, height: diameter)
            .position(gaugeDock?.center ?? CGPoint(x: proxy.size.width / 2, y: layout.centerY))
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// Keep the localized readout, including lower bounds, within the dial.
/// Break before a numeric component only after a word. Thousands separators
/// and the space between a number and its unit are part of the same line.
enum JarLifetimeGaugeText {
    static func lines(for label: String) -> [String] {
        // Short readouts fit below the clock in the smallest 56 pt dock.
        guard label.count > 5 else { return [label] }
        var lines: [String] = []
        var start = label.startIndex
        var hasWord = false
        for index in label.indices {
            if label[index].isLetter {
                hasWord = true
            } else if hasWord, label[index].isNumber {
                lines.append(label[start..<index].trimmingCharacters(in: .whitespaces))
                start = index
                hasWord = false
            }
        }
        lines.append(String(label[start...]))
        return lines
    }
}

/// Flat, fixed instrumentation uses none of the facets, cut edges, bloom,
/// or motion of the touchable gems. Its face remains quiet and legible while
/// theme colours survive as small indexed marks around the time readout.
private struct JarLifetimeGauge: View {
    let label: String
    let progressFraction: Double?
    let shares: [GemColorShare]

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        GeometryReader { proxy in
            let diameter = min(proxy.size.width, proxy.size.height)
            let increased = contrast == .increased
            let fraction = progressFraction.map { min(1, max(0, $0)) }
            let ringDiameter = diameter * 0.93
            let tickRadius = diameter * 0.37
            ZStack {
                Circle()
                    .fill(PomoGemTheme.background.opacity(reduceTransparency ? 1 : 0.94))
                Circle()
                    .stroke(
                        JarLifetimeCoreBackdrop.orbitCopper.opacity(increased ? 0.85 : 0.42),
                        lineWidth: increased ? 1.3 : 0.8
                    )
                Circle()
                    .stroke(.white.opacity(increased ? 0.22 : 0.08), lineWidth: 2)
                    .frame(width: ringDiameter, height: ringDiameter)
                if let fraction, fraction > 0 {
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(
                            JarLifetimeCoreBackdrop.orbitCopper.opacity(increased ? 1 : 0.90),
                            style: StrokeStyle(lineWidth: 2, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                        .frame(width: ringDiameter, height: ringDiameter)
                }
                ForEach(0..<20, id: \.self) { index in
                    let angle = Angle.degrees(Double(index) * 18)
                    let position = (Double(index) + 0.5) / 20
                    let lit = fraction.map { position <= $0 } ?? false
                    let color = shares.isEmpty
                        ? JarLifetimeCoreBackdrop.orbitCopper
                        : Color(hex: JarLifetimeCoreBackdrop.shareColorHex(shares: shares, position: position))
                    Capsule()
                        .fill(lit ? color.opacity(0.90) : .white.opacity(increased ? 0.40 : 0.18))
                        .frame(width: 1.3, height: index.isMultiple(of: 5) ? 5 : 3)
                        .rotationEffect(angle)
                        .offset(
                            x: CGFloat(sin(angle.radians)) * tickRadius,
                            y: -CGFloat(cos(angle.radians)) * tickRadius
                        )
                }
                let lines = JarLifetimeGaugeText.lines(for: label)
                VStack(spacing: lines.count == 1 ? 3 : 1) {
                    if lines.count < 3 {
                        Image(systemName: "clock")
                            .font(.system(size: diameter * 0.13, weight: .medium))
                            .foregroundStyle(JarLifetimeCoreBackdrop.orbitCopper.opacity(0.85))
                    }
                    VStack(spacing: 0) {
                        ForEach(lines.indices, id: \.self) { index in
                            // The lower edge of the dial curves in toward the ticks.
                            let lower = lines.count > 1 && index == lines.count - 1
                            Text(lines[index])
                                .lineLimit(1)
                                .minimumScaleFactor(0.38)
                                .frame(width: diameter * (lower ? 0.50 : 0.61))
                        }
                    }
                    .font(.system(size: diameter * (lines.count == 1 ? 0.155 : 0.13), weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.92))
                }
            }
            .frame(width: diameter, height: diameter)
            .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

private struct LifetimeCoreShape: Shape {
    let pointCount: Int

    func path(in rect: CGRect) -> Path {
        let count = max(6, pointCount)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) * 0.46
        var path = Path()
        for index in 0 ..< count {
            let angle = -Double.pi / 2 + Double(index) / Double(count) * Double.pi * 2
            let modulation: CGFloat = index.isMultiple(of: 2) ? 1 : 0.89
            let point = CGPoint(
                x: center.x + CGFloat(cos(angle)) * radius * modulation,
                y: center.y + CGFloat(sin(angle)) * radius * modulation
            )
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

/// A four-pointed 星 (D7): one per 100 hours on the time core's outer ring.
private struct JourneyStarShape: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let inner = outer * 0.36
        var path = Path()
        for index in 0 ..< 8 {
            let angle = -Double.pi / 2 + Double(index) * Double.pi / 4
            let reach = index.isMultiple(of: 2) ? outer : inner
            let point = CGPoint(
                x: center.x + CGFloat(cos(angle)) * reach,
                y: center.y + CGFloat(sin(angle)) * reach
            )
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

/// 冠 (1,000 hours): a three-pointed band, engraved in copper.
private struct JourneyCrownShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + h))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + h * 0.30))
        path.addLine(to: CGPoint(x: rect.minX + w * 0.27, y: rect.minY + h * 0.58))
        path.addLine(to: CGPoint(x: rect.minX + w * 0.50, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + w * 0.73, y: rect.minY + h * 0.58))
        path.addLine(to: CGPoint(x: rect.minX + w, y: rect.minY + h * 0.30))
        path.addLine(to: CGPoint(x: rect.minX + w, y: rect.minY + h))
        path.closeSubpath()
        return path
    }
}

/// ゾウ (10,000 hours): a small side silhouette facing left (body, head,
/// ear, trunk and four legs), engraved in copper.
private struct JourneyElephantShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        func r(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
            CGRect(x: rect.minX + x * w, y: rect.minY + y * h, width: width * w, height: height * h)
        }
        var path = Path()
        path.addEllipse(in: r(0.30, 0.10, 0.68, 0.62))
        path.addEllipse(in: r(0.08, 0.06, 0.36, 0.50))
        path.addRoundedRect(in: r(0.02, 0.36, 0.13, 0.64), cornerSize: CGSize(width: 0.06 * w, height: 0.06 * w))
        for x in [0.36, 0.52, 0.72, 0.86] as [CGFloat] {
            path.addRect(r(x, 0.55, 0.10, 0.45))
        }
        return path
    }
}

/// The apex of the 星 ring: 冠 and ゾウ side by side on a small dark plate
/// with a copper rim, a count beside each glyph from two on. Bounded: at
/// most two glyphs and two short numbers, whatever the lifetime.
private struct JourneyApexClasp: View {
    let crowns: Int
    let elephants: Int
    let increased: Bool

    var body: some View {
        HStack(spacing: 3) {
            if crowns > 0 {
                glyph(JourneyCrownShape(), width: 9, height: 7, count: crowns)
            }
            if elephants > 0 {
                glyph(JourneyElephantShape(), width: 11, height: 7.5, count: elephants)
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 10)
        .background(PomoGemTheme.background.opacity(increased ? 0.85 : 0.60), in: Capsule())
        .overlay {
            Capsule().stroke(
                JarLifetimeCoreBackdrop.orbitCopper.opacity(increased ? 0.95 : 0.55),
                lineWidth: increased ? 1 : 0.7
            )
        }
        .fixedSize()
    }

    private func glyph<S: Shape>(_ shape: S, width: CGFloat, height: CGFloat, count: Int) -> some View {
        HStack(spacing: 1) {
            shape
                .fill(JarLifetimeCoreBackdrop.orbitCopper.opacity(increased ? 1 : 0.92))
                .frame(width: width, height: height)
            if count > 1 {
                Text(verbatim: PomoGemLocale.grouped(count, locale: PomoGemLocale.current))
                    .font(.system(size: 7.5, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(JarLifetimeCoreBackdrop.orbitCopper)
                    .fixedSize()
            }
        }
    }
}

private struct DiamondSlot: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
        path.closeSubpath()
        return path
    }
}

/// The jar's baked gem art as a SwiftUI view (Docs/GemExperienceDesign.md
/// §7.2–7.3): the same body image the Home jar shows, with the
/// screen-fixed light rig (pavilion shade, key light) laid over it and an
/// optional soft halo. One source of art for the fusion sheet, the
/// Overview and the share cards, so a ×10 looks the same everywhere.
struct GemArtworkStone: View {
    let spec: GemArtworkSpec
    var glowHex: String?
    var glowOpacity: Double = 0.42
    /// Differentiate Without Color marks; nil follows the setting (a
    /// colourless waiting slot or an achievement passes false).
    var themeMarks: Bool?

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            let radius = side / 2
            let sprite = GemArtwork.bodySpriteSize(radius: radius)
            let spec = spec.withThemeMarks(
                themeMarks ?? GemThemeMark.isEnabled(environment: differentiateWithoutColor)
            )
            ZStack {
                if let glowHex {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    Color(hex: glowHex).opacity(reduceTransparency ? glowOpacity * 0.45 : glowOpacity),
                                    Color(hex: glowHex).opacity(reduceTransparency ? glowOpacity * 0.15 : glowOpacity * 0.32),
                                    .clear
                                ],
                                center: .center,
                                startRadius: radius * 0.55,
                                endRadius: radius * 1.35
                            )
                        )
                        .frame(width: side * 1.4, height: side * 1.4)
                }
                Image(uiImage: GemArtwork.bodyImage(for: spec, radius: radius, scale: displayScale))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: sprite.width, height: sprite.height)
                Image(uiImage: GemArtwork.lightRigShadeImage)
                    .resizable()
                    .frame(width: side, height: side)
                Image(uiImage: GemArtwork.lightRigAddImage)
                    .resizable()
                    .frame(width: side, height: side)
                    .blendMode(.plusLighter)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityHidden(true)
    }

    /// The Home art of a crystal holding `grams` (rung by contained grams,
    /// never by level: D8).
    static func aggregateSpec(grams: Int, colors: [GemColorShare], variant: Int = 0) -> GemArtworkSpec {
        GemArtworkSpec(
            rung: GemCutLadder.standard.rung(aggregateGrams: grams),
            colors: colors,
            variant: variant % GemArtworkSpec.variantCount,
            isMuted: false,
            showsDashedRing: false
        )
    }

    /// The Home art of one measured loose gem.
    static func looseSpec(hex: String, variant: Int = 0) -> GemArtworkSpec {
        GemArtworkSpec(
            rung: GemCutLadder.standard.loose,
            colors: [GemColorShare(hex: hex, fraction: 1)],
            variant: variant % GemArtworkSpec.variantCount,
            isMuted: false,
            showsDashedRing: false
        )
    }
}

/// The Overview's crystal: the Home jar's own gem art at the rung of the
/// grams it holds (an achievement shows the copper-set step cut), with the
/// time label on the same dark plate as in the jar. It breathes gently and
/// stays still with Reduce Motion.
struct ProgressCrystalGlyph: View {
    let completionCount: Int
    let colorHex: String
    var level = 1
    var showsCount = false
    /// Grams the crystal holds; defaults to `completionCount` 25-minute
    /// gems when unknown.
    var grams: Int? = nil
    var colorShares: [GemColorShare]? = nil
    var isAchievement = false

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    /// UI tests force Reduce Motion through this seam (as Home and the jar do).
    @Environment(\.pomogemReduceMotionOverride) private var reduceMotionOverride
    private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @Environment(\.displayScale) private var displayScale
    @AppStorage(JarEffectsIntensity.defaultsKey) private var effectsIntensity: JarEffectsIntensity = .standard
    @State private var breath = false

    /// 演出の強さ in effect (D17): Reduce Motion implies 控えめ.
    private var effects: JarEffectsIntensity {
        .resolved(preference: effectsIntensity, reduceMotion: reduceMotion)
    }

    private var spec: GemArtworkSpec {
        let colors = colorShares.flatMap { $0.isEmpty ? nil : $0 } ?? [GemColorShare(hex: colorHex, fraction: 1)]
        if isAchievement {
            return GemArtworkSpec(
                rung: GemCutLadder.standard.achievement,
                colors: colors,
                variant: 0,
                isMuted: false,
                showsDashedRing: false
            )
        }
        let contained = grams ?? max(1, completionCount) * Constants.Mass.measuredPebbleGrams
        return GemArtworkStone.aggregateSpec(grams: contained, colors: colors, variant: level)
    }

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                GemArtworkStone(spec: spec, glowHex: colorHex, glowOpacity: 0.40 * Double(effects.haloScale), themeMarks: isAchievement ? false : nil)
                    .frame(width: side * 0.80, height: side * 0.80)
                    .scaleEffect(breath ? 1.018 : 0.99)

                if showsCount {
                    // Shared engraving geometry carries time; source-session
                    // count is never a crystal denomination.
                    let text = DurationPresentation.focusLabel(grams: grams ?? NonnegativeIntPolicy.multiplying(max(0, completionCount), Constants.Mass.measuredPebbleGrams))
                    let fontSize = GemArtwork.countTagFontSize(sceneRadius: side * 0.40)
                    let tag = GemArtwork.countEngravingSize(text: text, fontSize: fontSize, style: .copperTag)
                    // Below the theme marks when they show (round 14).
                    let drop = GemArtwork.countTagDrop(
                        colors: spec.colors,
                        radius: side * 0.40,
                        countLineHeight: tag.height,
                        showsThemeMarks: !isAchievement && GemThemeMark.isEnabled(environment: differentiateWithoutColor)
                    )
                    Image(uiImage: GemArtwork.countEngravingImage(text: text, fontSize: fontSize, style: .copperTag, scale: displayScale))
                        .resizable()
                        .frame(width: tag.width, height: tag.height)
                        .offset(y: side * 0.40 * drop)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .onAppear { updateMotion() }
        .onChange(of: effects) { _, _ in updateMotion() }
        .accessibilityHidden(true)
    }

    private func updateMotion() {
        guard effects.allowsBreathing,
              !LocalPreviewLaunchPolicy.isUITestModeForCurrentProcess
        else {
            breath = false
            return
        }
        breath = false
        withAnimation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true)) {
            breath = true
        }
    }
}
