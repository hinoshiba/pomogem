import Observation
import SwiftUI
import UIKit

enum AppTab: Hashable {
    case jar
    case log
    case settings
    case settingsPage(SettingsPage)
    /// The Screen Time settings pushed straight from Home's menu, the same
    /// page Settings links to.
    case screenTime

    /// A direct theme entry has the same back route as an index category.
    /// Rebuilding the path after an iCloud remount preserves that route too.
    var navigationPath: [AppTab] {
        switch self {
        case .jar: []
        case let .settingsPage(page): [.settings, .settingsPage(page)]
        default: [self]
        }
    }
}

/// What the user was doing when a Pro feature sent them to the paywall. A
/// purchase resumes it once the sheet has closed; a cancel discards it.
enum PaywallPendingIntent: Equatable {
    case homeCustomDuration
    /// settings-08. The 「カスタム」 tile of Settings' default focus duration.
    case settingsCustomDuration
}

enum ShareScope: Equatable {
    case all
    case month(Date)
    case aggregate(id: UUID, monthLabel: String)

    /// Resolve the Gregorian month once per card. A completion or stone at
    /// midnight on the first of the next month belongs only to that month.
    func dateFilter(calendar: Calendar = PomoGemCalendar.gregorian) -> (Date) -> Bool {
        switch self {
        case .all:
            return { _ in true }
        case let .month(monthStart):
            guard let month = calendar.dateInterval(of: .month, for: monthStart) else {
                return { _ in false }
            }
            let dates = month.start ..< month.end
            return { dates.contains($0) }
        case .aggregate:
            // Aggregate membership is ID-based and cannot be inferred from a date.
            return { _ in false }
        }
    }

    var periodLabel: String {
        switch self {
        case .all:
            // The lifetime card covers everything so far, not one day. A bare
            // date here made a saved or reposted card read as that day's
            // result (history-08).
            return String(
                localized: "これまで",
                table: "Share",
                comment: "Share card period label for the whole history"
            )
        case let .month(monthStart):
            // DateText on the Gregorian calendar StrataMath buckets months
            // with: the same 「2026年9月」, and "September 2026" in English.
            return DateText.yearMonth(monthStart)
        case let .aggregate(_, monthLabel):
            return Self.displayMonthLabel(monthLabel)
        }
    }

    /// A crystal's month is handed over as the Japanese label its receipt
    /// stores (`StrataMath.monthLabel`, 「2026年9月」), which also reaches
    /// 1.0.2 devices and is never localized (Docs/Localization.md). It is
    /// read back into its month and named in the app's language; a label in
    /// any other shape is shown as stored.
    static func displayMonthLabel(
        _ storedLabel: String,
        locale: Locale = PomoGemLocale.current,
        timeZone: TimeZone = .current
    ) -> String {
        guard let month = storedMonth(storedLabel, timeZone: timeZone) else { return storedLabel }
        return DateText.yearMonth(month, locale: locale, timeZone: timeZone)
    }

    /// The first day of the month a stored 「YYYY年M月」 label names.
    static func storedMonth(_ storedLabel: String, timeZone: TimeZone = .current) -> Date? {
        // l10n-ignore: parses the persisted Japanese month label, which is data (StrataMath.monthLabel)
        let parts = storedLabel.split(separator: "年", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[1].hasSuffix("月"), // l10n-ignore: the persisted label's month marker
              let year = Int(parts[0]),
              let month = Int(parts[1].dropLast()),
              (1...12).contains(month)
        else { return nil }
        return PomoGemCalendar.gregorian(timeZone: timeZone)
            .date(from: DateComponents(year: year, month: month, day: 1))
    }
}

@MainActor
@Observable
final class AppRouter {
    var selectedTab: AppTab = .jar {
        didSet {
#if DEBUG
            if oldValue != .log, selectedTab == .log {
                logLoadAudit.begin(.open)
            }
            guard oldValue != .settings, selectedTab == .settings else { return }
            beginSettingsRenderAuditIfNeeded()
#endif
        }
    }
    var toast: ToastMessage?
    var paywallPresented = false
    var paywallContext: PaywallContext = .settings
    private(set) var pendingPaywallIntent: PaywallPendingIntent?
    private(set) var homeCustomDurationResumeRequested = false
    private(set) var settingsCustomDurationResumeRequested = false
    /// Latches once for this process. Home can be recomputed many times while
    /// maintenance saves projections; only the first incomplete rootless page
    /// may ask Root to advance the durable sessions generation.
    private(set) var localSessionMaintenanceRequestedThisProcess = false
    var sharePresented = false
    var shareScope: ShareScope = .all
    private(set) var focusPresentationIsActive = false
    var recoveredFocus: RecoveredFocusRequest?
    var deferredFocusRecovery: RecoveredFocusRequest?
    var recoveredBreak: BreakRecoveryEnvelope?
    var cloudFocusRecoveryOffer: CloudFocusRecoveryOffer?
    /// A start asked for from a widget, a link or an App Shortcut. Root sets
    /// it only after it has brought the jar forward; Home consumes it once,
    /// under its start button's rules (FocusStartEntryPolicy).
    var pendingFocusStart: PendingFocusStart?

    /// The currently rendered bottle is retained so share cards can capture the exact
    /// SpriteKit composition instead of approximating it with a second layout engine.
    @ObservationIgnored
    var jarScene: JarScene?

    @ObservationIgnored
    private var toastTask: Task<Void, Never>?

#if DEBUG
    /// UI tests read the completed sample, rather than timing XCUI's element
    /// lookup, synthesized tap, quiescence wait, and one-second polling cadence.
    /// The start is captured inside the app when routing actually begins.
    private(set) var settingsRenderAuditValue: String?

    @ObservationIgnored
    private var settingsRenderAuditStartedAt: TimeInterval?

    /// 記録's loads, timed from the tap that opens it (see LogLoadAudit).
    let logLoadAudit = LogLoadAudit()

    private func beginSettingsRenderAuditIfNeeded() {
        guard LocalPreviewLaunchPolicy.isUITestModeForCurrentProcess else { return }
        settingsRenderAuditValue = nil
        settingsRenderAuditStartedAt = ProcessInfo.processInfo.systemUptime
    }

    func completeSettingsRenderAudit(
        subjectCount: Int,
        preferenceCount: Int,
        resetMarkerCount: Int
    ) {
        guard settingsRenderAuditValue == nil,
              let startedAt = settingsRenderAuditStartedAt else { return }
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - startedAt)
        let milliseconds = Int((elapsed * 1_000).rounded())
        settingsRenderAuditStartedAt = nil
        settingsRenderAuditValue = [
            "milliseconds=\(milliseconds)",
            "subjects=\(subjectCount)",
            "preferences=\(preferenceCount)",
            "resetMarkers=\(resetMarkerCount)"
        ].joined(separator: ";")
    }
#endif

    func showToast(_ text: String, symbol: String? = nil, duration: Duration = .seconds(3)) {
        toastTask?.cancel()
        let appearsAnimation: Animation? = UIAccessibility.isReduceMotionEnabled
            ? nil
            : .spring(response: 0.36, dampingFraction: 0.84)
        withAnimation(appearsAnimation) {
            toast = ToastMessage(text: text, symbol: symbol)
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(UIAccessibility.isReduceMotionEnabled ? nil : .easeOut(duration: 0.2)) {
                    self?.toast = nil
                }
            }
        }
    }

    func beginFocusPresentation() {
        guard !focusPresentationIsActive else { return }
        focusPresentationIsActive = true
    }

    func completeFocusPresentation() {
        guard focusPresentationIsActive else { return }
        focusPresentationIsActive = false
    }

    func presentPaywall(
        from context: PaywallContext,
        pendingIntent: PaywallPendingIntent? = nil
    ) {
        paywallContext = context
        pendingPaywallIntent = pendingIntent
        paywallPresented = true
    }

    func resolvePaywallDismissal(isPro: Bool) {
        let intent = pendingPaywallIntent
        pendingPaywallIntent = nil

        guard isPro, let intent else { return }
        switch intent {
        case .homeCustomDuration:
            homeCustomDurationResumeRequested = true
        case .settingsCustomDuration:
            settingsCustomDurationResumeRequested = true
        }
    }

    func consumeHomeCustomDurationResumeRequest() -> Bool {
        guard homeCustomDurationResumeRequested else { return false }
        homeCustomDurationResumeRequested = false
        return true
    }

    func consumeSettingsCustomDurationResumeRequest() -> Bool {
        guard settingsCustomDurationResumeRequested else { return false }
        settingsCustomDurationResumeRequested = false
        return true
    }

    @discardableResult
    func requestLocalSessionMaintenanceOnce() -> Bool {
        guard !localSessionMaintenanceRequestedThisProcess else { return false }
        localSessionMaintenanceRequestedThisProcess = true
        return true
    }

    func presentShare(scope: ShareScope = .all) {
        shareScope = scope
        sharePresented = true
    }
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let symbol: String?
}

struct ToastOverlay: View {
    let message: ToastMessage

    var body: some View {
        HStack(spacing: 10) {
            if let symbol = message.symbol {
                Image(systemName: symbol)
                    .foregroundStyle(PomoGemTheme.amber)
            }
            Text(message.text)
                .font(.system(.subheadline, design: .rounded, weight: .bold))
                .foregroundStyle(PomoGemTheme.text)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay { Capsule().stroke(PomoGemTheme.amber.opacity(0.28), lineWidth: 1) }
        .shadow(color: .black.opacity(0.32), radius: 24, y: 12)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("app.toast")
        .onAppear {
            guard UIAccessibility.isVoiceOverRunning else { return }
            UIAccessibility.post(notification: .announcement, argument: message.text)
        }
    }
}

struct RecoveredFocusRequest: Identifiable {
    let id: UUID
    let subject: Subject?
    let subjectSnapshot: FocusSubjectSnapshot
    let engine: PomodoroEngine
    let clockAnchor: ClockAnchor?
    let pendingCompletion: PomodoroCompletion?
    let scheduledCompletionNotificationDeliveryDate: Date?
    let dataEpochID: UUID?
    let origin: FocusRecoveryOrigin
    let allowsLocalNotifications: Bool
    /// The cause this device recorded when the timer became self-reported,
    /// carried from the local recovery envelope (nil for an older envelope).
    let demotionReason: FocusDemotionNoticeReason?

    init(
        subject: Subject?,
        subjectSnapshot: FocusSubjectSnapshot,
        engine: PomodoroEngine,
        clockAnchor: ClockAnchor?,
        pendingCompletion: PomodoroCompletion? = nil,
        scheduledCompletionNotificationDeliveryDate: Date? = nil,
        dataEpochID: UUID? = nil,
        origin: FocusRecoveryOrigin = .local,
        allowsLocalNotifications: Bool = true,
        demotionReason: FocusDemotionNoticeReason? = nil
    ) {
        id = pendingCompletion?.sessionID ?? engine.currentSessionID ?? UUID()
        self.subject = subject
        self.subjectSnapshot = subjectSnapshot
        self.engine = engine
        self.clockAnchor = clockAnchor
        self.pendingCompletion = pendingCompletion
        self.scheduledCompletionNotificationDeliveryDate =
            scheduledCompletionNotificationDeliveryDate
        self.dataEpochID = dataEpochID
        self.origin = origin
        self.allowsLocalNotifications = allowsLocalNotifications
        self.demotionReason = demotionReason
    }
}

enum FocusRecoveryOrigin: Equatable, Sendable {
    case local
    case iCloud
}

struct CloudFocusRecoveryOffer: Identifiable {
    let id: UUID
    let request: RecoveredFocusRequest
    let sourceRecordID: UUID
    let sourceRevision: Int
    let sourceOwnershipSequence: Int
    /// Which iPhone last wrote the offered record. Only another device's
    /// record makes continuing it a handoff rather than a resume.
    let sourceWriterDeviceID: String

    init(request: RecoveredFocusRequest, source: FocusSyncRecordSnapshot) {
        id = request.id
        self.request = request
        sourceRecordID = source.recordID
        sourceRevision = source.revision
        sourceOwnershipSequence = source.ownershipSequence
        sourceWriterDeviceID = source.writerDeviceID
    }
}
