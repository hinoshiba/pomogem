import UIKit
import XCTest
@testable import PomoGem

final class TimerOrientationTests: XCTestCase {
    @MainActor
    func testSwitcherCoversPresentedRecordsAndPreservesTheJarAndOtherWindows() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let other = UIWindow(windowScene: scene)
        let prompt = UIWindow(windowScene: scene)
        defer {
            for item in [window, other, prompt] {
                item.isHidden = true
                item.windowScene = nil
            }
        }
        let initialCount = window.subviews.count
        PomoGemAppDelegate.cover([window])
        XCTAssertEqual(window.subviews.count, initialCount)
        prompt.windowLevel = .alert
        prompt.isHidden = false
        other.isHidden = false
        window.isHidden = false
        let otherCount = other.subviews.count
        let promptCount = prompt.subviews.count
        let jar = UIView(frame: window.bounds)
        window.addSubview(jar)
        let count = window.subviews.count
        PomoGemAppDelegate.cover([window, prompt])
        let label = try XCTUnwrap(window.subviews.last as? UILabel)
        let name = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
        XCTAssertEqual(label.text, name)
        XCTAssertFalse(label.isUserInteractionEnabled)
        XCTAssertTrue(label.accessibilityElementsHidden)
        XCTAssertEqual(label.frame, window.bounds)
        XCTAssertTrue(label.autoresizingMask.contains([.flexibleWidth, .flexibleHeight]))
        let background = try XCTUnwrap(label.backgroundColor)
        for mode in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection { $0.userInterfaceStyle = mode }
            XCTAssertEqual(background.resolvedColor(with: traits).cgColor.alpha, 1)
        }

        let records = UIView(frame: window.bounds)
        window.addSubview(records)
        PomoGemAppDelegate.cover([window])
        XCTAssertTrue(window.subviews.last === label)
        XCTAssertEqual(window.subviews.count, count + 2)
        XCTAssertEqual(other.subviews.count, otherCount)
        XCTAssertEqual(prompt.subviews.count, promptCount)
        PomoGemAppDelegate.restore([other])
        XCTAssertTrue(label.superview === window)
        PomoGemAppDelegate.restore([window])
        PomoGemAppDelegate.restore([window])
        XCTAssertNil(label.superview)
        XCTAssertTrue(jar.superview === window)
        XCTAssertTrue(window.subviews.last === records)
    }

    func testHomeRevealRequiresPortraitBoundsAndCompletedActiveSceneTransition() {
        let portrait = CGSize(width: 390, height: 844)
        let landscape = CGSize(width: 844, height: 390)
        XCTAssertTrue(TimerPortraitReturnPolicy.isReady(
            interfaceOrientation: .portrait, windowSize: portrait,
            isTransitioning: false, sceneIsActive: true
        ))
        for interface in [UIInterfaceOrientation.landscapeLeft, .landscapeRight, .portraitUpsideDown, .unknown] {
            XCTAssertFalse(TimerPortraitReturnPolicy.isReady(
                interfaceOrientation: interface, windowSize: portrait,
                isTransitioning: false, sceneIsActive: true
            ), "Portrait dimensions do not make a differently oriented scene ready")
        }
        for size in [landscape, .zero] {
            XCTAssertFalse(TimerPortraitReturnPolicy.isReady(
                interfaceOrientation: .portrait, windowSize: size,
                isTransitioning: false, sceneIsActive: true
            ), "A new orientation value can arrive before final window bounds")
        }
        XCTAssertFalse(TimerPortraitReturnPolicy.isReady(
            interfaceOrientation: .portrait, windowSize: portrait,
            isTransitioning: true, sceneIsActive: true
        ), "Do not uncover the jar while UIKit is still animating")
        XCTAssertFalse(TimerPortraitReturnPolicy.isReady(
            interfaceOrientation: .portrait, windowSize: portrait,
            isTransitioning: false, sceneIsActive: false
        ), "Wait for foreground geometry after backgrounding during the handoff")
    }

    @MainActor
    func testReturnBeforeSceneAttachmentWaitsAndDoesNotChangeTheTimersSavedSelection() async throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = TimerOrientationSelection()
        let sessionID = UUID()
        let controller = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        controller.rotate()
        let prematureDismissal = expectation(description: "Do not dismiss without an attached portrait scene")
        prematureDismissal.isInverted = true
        controller.prepareToReturnToPortrait { prematureDismissal.fulfill() }
        controller.rotate()
        controller.followDevice()
        XCTAssertTrue(controller.isReturningToPortrait)
        XCTAssertEqual(controller.state.direction, .right)
        XCTAssertTrue(controller.state.isManual)
        await fulfillment(of: [prematureDismissal], timeout: 0.05)
        controller.disappear()

        let recovered = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        XCTAssertEqual(recovered.state.direction, .right,
                       "Returning Home must not overwrite the running session's recovery selection")
        XCTAssertFalse(recovered.isReturningToPortrait,
                       "Replacing a removed hierarchy must not inherit an abandoned dismissal")
    }

    @MainActor
    func testManualChoiceSurvivesReplacingTheSameTimerViewDuringAccountRevalidation() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = TimerOrientationSelection()
        let sessionID = UUID()
        let original = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        original.rotate()
        original.rotate()

        let recovered = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        XCTAssertEqual(recovered.state.direction, .down)
        XCTAssertTrue(recovered.state.isManual)
        recovered.rotate()

        let recoveredAgain = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        XCTAssertEqual(recoveredAgain.state.direction, .left)
        XCTAssertTrue(recoveredAgain.state.isManual)
        recoveredAgain.followDevice()
        let automatic = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        XCTAssertFalse(automatic.state.isManual)

        // The next timer starts from Settings instead of carrying a prior override.
        let fresh = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
        XCTAssertEqual(fresh.state.direction, .up)
        XCTAssertFalse(fresh.state.isManual)
    }

    @MainActor
    func testDiscardedViewInitialValuesDoNotEvictTheRunningTimersManualChoice() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = TimerOrientationSelection()
        let sessionID = UUID()
        let running = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        running.rotate()

        for _ in 0..<20 {
            _ = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
        }

        let recovered = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        XCTAssertEqual(recovered.state.direction, .right)
        XCTAssertTrue(recovered.state.isManual)
    }

    @MainActor
    func testReactivatingTheLiveTimerPreservesItsChoiceEvenAfterRecoveryCacheEviction() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = TimerOrientationSelection()
        let sessionID = UUID()
        let running = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        running.setActive(true)
        running.rotate()
        running.setActive(false)
        for _ in 0..<9 {
            let anotherTimer = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
            anotherTimer.rotate()
        }

        running.setActive(true)
        defer { running.disappear() }
        XCTAssertEqual(running.state.direction, .right)
        XCTAssertTrue(running.state.isManual)
        let recovered = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        XCTAssertEqual(recovered.state.direction, .right)
        XCTAssertTrue(recovered.state.isManual)
    }

    func testEverySavedDefaultCanBeLoadedFromThePersistentPreferences() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }

        for orientation in TimerDefaultOrientation.allCases {
            defaults.set(orientation.rawValue, forKey: TimerOrientationPreference.defaultsKey)
            let reopenedDefaults = try XCTUnwrap(UserDefaults(suiteName: domain))
            XCTAssertEqual(TimerOrientationPreference.load(defaults: reopenedDefaults), orientation)
            XCTAssertEqual(
                reopenedDefaults.persistentDomain(forName: domain)?[TimerOrientationPreference.defaultsKey] as? String,
                orientation.rawValue
            )
        }
    }

    func testMissingOrUnrecognizedPreferenceFallsBackToAutomatic() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }

        XCTAssertEqual(TimerOrientationPreference.load(defaults: defaults), .automatic)
        XCTAssertNil(defaults.object(forKey: TimerOrientationPreference.defaultsKey))
        for unsupportedValue in ["", "diagonal", "RIGHT"] {
            defaults.set(unsupportedValue, forKey: TimerOrientationPreference.defaultsKey)
            XCTAssertEqual(TimerOrientationPreference.load(defaults: defaults), .automatic)
        }
    }

    func testEveryDefaultSetsTheInitialDirectionAndSensorMode() {
        let expectations: [(TimerDefaultOrientation, TimerOrientation, Bool)] = [
            (.automatic, .up, false),
            (.up, .up, true),
            (.right, .right, true),
            (.down, .down, true),
            (.left, .left, true)
        ]

        for (preference, expectedDirection, expectedManual) in expectations {
            let state = TimerOrientationState(defaultOrientation: preference)
            XCTAssertEqual(state.direction, expectedDirection)
            XCTAssertEqual(state.rotationDegrees, expectedDirection.degrees)
            XCTAssertEqual(state.isManual, expectedManual)
        }
    }

    func testFixedDefaultsIgnoreSensorSamplesUntilAutomaticIsSelected() {
        for preference in [TimerDefaultOrientation.up, .right, .down, .left] {
            var state = TimerOrientationState(defaultOrientation: preference)
            let initialDirection = state.direction
            for device in [UIDeviceOrientation.portrait, .landscapeLeft,
                           .portraitUpsideDown, .landscapeRight] {
                state.receive(device, isLocked: false)
                XCTAssertEqual(state.direction, initialDirection)
                XCTAssertTrue(state.isManual)
            }

            state.followDevice(.portrait, isLocked: false)
            XCTAssertEqual(state.direction, .up)
            XCTAssertFalse(state.isManual)
            state.receive(.landscapeLeft, isLocked: false)
            XCTAssertEqual(state.direction, .right)
        }
    }

    @MainActor
    func testNewSessionsUseEverySavedDefaultWithoutPersistingTimerOverrides() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = TimerOrientationSelection()

        for preference in TimerDefaultOrientation.allCases {
            defaults.set(preference.rawValue, forKey: TimerOrientationPreference.defaultsKey)
            let original = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
            original.rotate()
            original.rotate()
            XCTAssertEqual(TimerOrientationPreference.load(defaults: defaults), preference)
            original.followDevice()
            XCTAssertEqual(TimerOrientationPreference.load(defaults: defaults), preference)

            let next = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
            XCTAssertEqual(next.state.direction, preference.direction ?? .up)
            XCTAssertEqual(next.state.isManual, preference != .automatic)
            XCTAssertEqual(TimerOrientationPreference.load(defaults: defaults), preference)
        }
    }

    @MainActor
    func testChangedDefaultAppliesToNewSessionsWhileTheRunningSessionKeepsItsOverride() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = TimerOrientationSelection()
        let sessionID = UUID()
        defaults.set(TimerDefaultOrientation.right.rawValue, forKey: TimerOrientationPreference.defaultsKey)
        let running = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        running.rotate()
        XCTAssertEqual(running.state.direction, .down)

        defaults.set(TimerDefaultOrientation.left.rawValue, forKey: TimerOrientationPreference.defaultsKey)
        let recovered = TimerOrientationController(sessionID: sessionID, selection: selection, defaults: defaults)
        XCTAssertEqual(recovered.state.direction, .down)
        XCTAssertTrue(recovered.state.isManual)
        let next = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
        XCTAssertEqual(next.state.direction, .left)
        XCTAssertTrue(next.state.isManual)

        defaults.set(TimerDefaultOrientation.automatic.rawValue, forKey: TimerOrientationPreference.defaultsKey)
        let automatic = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
        XCTAssertEqual(automatic.state.direction, .up)
        XCTAssertFalse(automatic.state.isManual)
    }

    @MainActor
    func testCompleteDataDeletionRestoresAutomaticForTheNextTimerForEveryDefault() throws {
        let (defaults, domain) = try isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: domain) }
        let selection = TimerOrientationSelection()

        for preference in TimerDefaultOrientation.allCases {
            defaults.set(preference.rawValue, forKey: TimerOrientationPreference.defaultsKey)
            let previous = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
            previous.rotate()

            try CompleteDataDeletionDefaultsCleaner.clear(defaults: defaults, persistentDomainName: domain)

            XCTAssertNil(defaults.object(forKey: TimerOrientationPreference.defaultsKey))
            XCTAssertEqual(TimerOrientationPreference.load(defaults: defaults), .automatic)
            let next = TimerOrientationController(sessionID: UUID(), selection: selection, defaults: defaults)
            XCTAssertEqual(next.state.direction, .up)
            XCTAssertFalse(next.state.isManual)
        }
    }

    @MainActor
    func testSelectionRetainsRecentSessionOverridesWithoutKeepingUnlimitedHistory() {
        let selection = TimerOrientationSelection()
        let oldestSessionID = UUID()
        var oldest = selection.state(for: oldestSessionID, defaultOrientation: .automatic)
        oldest.rotate()
        selection.update(oldest, for: oldestSessionID)
        let recentSessionIDs = (0..<8).map { _ in UUID() }
        for sessionID in recentSessionIDs {
            var state = selection.state(for: sessionID, defaultOrientation: .automatic)
            state.rotate()
            state.rotate()
            selection.update(state, for: sessionID)
        }

        for sessionID in recentSessionIDs {
            let retained = selection.state(for: sessionID, defaultOrientation: .left)
            XCTAssertEqual(retained.direction, .down)
            XCTAssertTrue(retained.isManual)
        }
        let expired = selection.state(for: oldestSessionID, defaultOrientation: .left)
        XCTAssertEqual(expired.direction, .left)
        XCTAssertTrue(expired.isManual)
    }

    func testPhysicalDeviceDirectionsKeepTheTimerUpright() {
        // UIDevice's landscape name describes the camera edge. The timer
        // therefore turns the opposite way inside the upright app scene.
        let expectations: [(UIDeviceOrientation, TimerOrientation)] = [
            (.portrait, .up),
            (.landscapeLeft, .right),
            (.portraitUpsideDown, .down),
            (.landscapeRight, .left)
        ]

        for (device, expected) in expectations {
            var state = TimerOrientationState()
            state.receive(device, isLocked: false)
            XCTAssertEqual(state.direction, expected)
            XCTAssertFalse(state.isManual)
        }
    }

    func testFlatAndUnknownSamplesPreserveTheLastReadableDirection() {
        var state = TimerOrientationState()
        state.receive(.landscapeRight, isLocked: false)

        for device in [UIDeviceOrientation.faceUp, .faceDown, .unknown] {
            XCTAssertNil(TimerOrientation(deviceOrientation: device))
            state.receive(device, isLocked: false)
            XCTAssertEqual(state.direction, .left)
            XCTAssertFalse(state.isManual)
        }
    }

    func testNativeInterfaceDirectionsMatchThePhysicalTimerDirections() {
        // UIKit names landscape interface orientations opposite to the device
        // sensor: a camera on the left needs clockwise content rotation.
        let expectations: [(UIDeviceOrientation, TimerOrientation, UIInterfaceOrientation, UIInterfaceOrientationMask)] = [
            (.portrait, .up, .portrait, .portrait),
            (.landscapeLeft, .right, .landscapeRight, .landscapeRight),
            (.portraitUpsideDown, .down, .portraitUpsideDown, .portraitUpsideDown),
            (.landscapeRight, .left, .landscapeLeft, .landscapeLeft)
        ]

        for (device, direction, interface, mask) in expectations {
            XCTAssertEqual(TimerOrientation(deviceOrientation: device), direction)
            XCTAssertEqual(direction.interfaceOrientation, interface)
            XCTAssertEqual(direction.interfaceMask, mask)
            XCTAssertEqual(TimerOrientation(interfaceOrientation: interface), direction)
        }
        XCTAssertNil(TimerOrientation(interfaceOrientation: .unknown))
    }

    func testNativeRotationLeavesNoExtraContentRotationOrSecondAxisSwap() {
        let portraitSafeSize = CGSize(width: 393, height: 759)
        let landscapeSafeSize = CGSize(width: 734, height: 372)

        for direction in TimerOrientation.allCases {
            let available = direction.isLandscape ? landscapeSafeSize : portraitSafeSize
            let residual = direction.relative(to: direction.interfaceOrientation)

            XCTAssertEqual(residual, .up,
                           "A completed native turn must not rotate the timer a second time")
            XCTAssertEqual(residual.contentSize(in: available), available,
                           "UIKit already changed the landscape scene's width and height")
        }

        XCTAssertEqual(TimerOrientation.down.relative(to: .portrait), .down,
                       "An unsupported upside-down scene retains the readable 180-degree fallback")
        XCTAssertEqual(TimerOrientation.down.relative(to: .portrait).contentSize(in: portraitSafeSize),
                       portraitSafeSize)
        XCTAssertEqual(TimerOrientation.right.relative(to: .unknown), .right,
                       "Before the scene attaches, use the original portrait coordinate system")
    }

    func testRelativeRotationPreservesTheDesiredPhysicalTopForEveryNativeSceneDirection() {
        let sceneAngles: [(UIInterfaceOrientation, CGFloat)] = [
            (.portrait, 0),
            (.landscapeRight, .pi / 2),
            (.portraitUpsideDown, .pi),
            (.landscapeLeft, -.pi / 2)
        ]
        let timerTops: [(TimerOrientation, CGPoint)] = [
            (.up, CGPoint(x: 0, y: -1)),
            (.right, CGPoint(x: 1, y: 0)),
            (.down, CGPoint(x: 0, y: 1)),
            (.left, CGPoint(x: -1, y: 0))
        ]

        for (interface, sceneAngle) in sceneAngles {
            for (direction, expectedTop) in timerTops {
                let residual = direction.relative(to: interface)
                let actualTop = CGPoint(x: 0, y: -1)
                    .applying(CGAffineTransform(rotationAngle: residual.degrees * .pi / 180))
                    .applying(CGAffineTransform(rotationAngle: sceneAngle))

                XCTAssertEqual(actualTop.x, expectedTop.x, accuracy: 0.0001)
                XCTAssertEqual(actualTop.y, expectedTop.y, accuracy: 0.0001)
            }
        }
    }

    func testManualRotationCyclesThroughAllFourDirectionsAndHoldsItsSelection() {
        var state = TimerOrientationState()

        for expected in [TimerOrientation.right, .down, .left, .up] {
            state.rotate()
            XCTAssertEqual(state.direction, expected)
            XCTAssertTrue(state.isManual)

            for locked in [false, true] {
                for device in [UIDeviceOrientation.portrait, .landscapeLeft,
                               .portraitUpsideDown, .landscapeRight] {
                    state.receive(device, isLocked: locked)
                    XCTAssertEqual(state.direction, expected)
                    XCTAssertTrue(state.isManual)
                }
            }
        }
    }

    func testManualRotationCrossesUprightWithoutReversingTheAnimation() {
        var state = TimerOrientationState()

        for step in 1...8 {
            let previousAngle = state.rotationDegrees
            state.rotate()
            XCTAssertEqual(state.rotationDegrees - previousAngle, 90)
            XCTAssertEqual(state.rotationDegrees, Double(step * 90))
        }
        XCTAssertEqual(state.direction, .up)
    }

    func testAutomaticRotationTakesTheShortPathAcrossUpright() {
        var state = TimerOrientationState()
        state.receive(.landscapeRight, isLocked: false)
        XCTAssertEqual(state.rotationDegrees, -90)
        state.receive(.portrait, isLocked: false)
        XCTAssertEqual(state.rotationDegrees, 0)

        for device in [UIDeviceOrientation.landscapeLeft, .portraitUpsideDown,
                       .landscapeRight, .portrait] {
            let previousAngle = state.rotationDegrees
            state.receive(device, isLocked: false)
            XCTAssertEqual(state.rotationDegrees - previousAngle, 90)
        }
        XCTAssertEqual(state.direction, .up)
        XCTAssertEqual(state.rotationDegrees, 360)

        state.receive(.portrait, isLocked: false)
        XCTAssertEqual(state.rotationDegrees, 360,
                       "Repeated sensor samples must not restart the animation")
    }

    func testReturningToAutomaticPreservesTheAccumulatedAnimationAngle() {
        var state = TimerOrientationState()
        for _ in 0..<5 { state.rotate() }
        XCTAssertEqual(state.rotationDegrees, 450)

        state.followDevice(.portrait, isLocked: false)
        XCTAssertEqual(state.direction, .up)
        XCTAssertEqual(state.rotationDegrees, 360,
                       "Auto must turn back 90 degrees after a manual full turn")
        XCTAssertFalse(state.isManual)
    }

    func testSceneLockFreezesAutomaticDirectionAndManualRotationStillWorks() {
        var state = TimerOrientationState()
        state.receive(.landscapeLeft, isLocked: false)
        state.receive(.portraitUpsideDown, isLocked: true)
        XCTAssertEqual(state.direction, .right)
        XCTAssertFalse(state.isManual)

        state.receive(.portraitUpsideDown, isLocked: false)
        XCTAssertEqual(state.direction, .down)

        state.rotate()
        state.receive(.portrait, isLocked: true)
        XCTAssertEqual(state.direction, .left)
        XCTAssertTrue(state.isManual)
    }

    func testReturningToAutomaticUsesTheCurrentDeviceDirection() {
        var state = TimerOrientationState()
        state.rotate()
        state.followDevice(.landscapeRight, isLocked: false)
        XCTAssertEqual(state.direction, .left)
        XCTAssertFalse(state.isManual)

        state.receive(.portrait, isLocked: false)
        XCTAssertEqual(state.direction, .up)
    }

    func testReturningToAutomaticWhileLockedWaitsForAnUnlockedSample() {
        var state = TimerOrientationState()
        state.rotate()
        state.followDevice(.portraitUpsideDown, isLocked: true)
        XCTAssertEqual(state.direction, .right)
        XCTAssertFalse(state.isManual)

        state.receive(.landscapeRight, isLocked: true)
        XCTAssertEqual(state.direction, .right)
        state.receive(.portraitUpsideDown, isLocked: false)
        XCTAssertEqual(state.direction, .down)
    }

    func testReturningToAutomaticFromAFlatDeviceKeepsDirectionUntilUpright() {
        var state = TimerOrientationState()
        state.rotate()
        state.followDevice(.faceUp, isLocked: false)
        XCTAssertEqual(state.direction, .right)
        XCTAssertFalse(state.isManual)

        state.receive(.landscapeRight, isLocked: false)
        XCTAssertEqual(state.direction, .left)
    }

    func testEveryRotatedLayoutFitsTheSameSafeRectangle() {
        let safeRectangles = [
            CGSize(width: 320, height: 548),
            CGSize(width: 393, height: 759),
            CGSize(width: 430, height: 839)
        ]

        for available in safeRectangles {
            for direction in TimerOrientation.allCases {
                let size = direction.contentSize(in: available)
                XCTAssertEqual(size.width > size.height, direction.isLandscape)
                let transform = CGAffineTransform(
                    rotationAngle: direction.degrees * .pi / 180
                )
                let corners = [
                    CGPoint(x: -size.width / 2, y: -size.height / 2),
                    CGPoint(x: size.width / 2, y: -size.height / 2),
                    CGPoint(x: size.width / 2, y: size.height / 2),
                    CGPoint(x: -size.width / 2, y: size.height / 2)
                ].map { $0.applying(transform) }

                for corner in corners {
                    XCTAssertEqual(abs(corner.x), available.width / 2, accuracy: 0.0001)
                    XCTAssertEqual(abs(corner.y), available.height / 2, accuracy: 0.0001)
                }
            }
        }
    }

    func testNativeAndFallbackLayoutsStayInsideEachActualSceneSafeRectangle() {
        // Landscape safe areas are not simply the portrait dimensions swapped:
        // the camera cutout and home indicator occupy different screen edges.
        let scenes: [(UIInterfaceOrientation, CGSize)] = [
            (.portrait, CGSize(width: 393, height: 759)),
            (.landscapeRight, CGSize(width: 734, height: 372)),
            (.portraitUpsideDown, CGSize(width: 393, height: 759)),
            (.landscapeLeft, CGSize(width: 734, height: 372))
        ]

        for (interface, available) in scenes {
            for direction in TimerOrientation.allCases {
                let residual = direction.relative(to: interface)
                let size = residual.contentSize(in: available)
                let transform = CGAffineTransform(rotationAngle: residual.degrees * .pi / 180)
                let corners = [
                    CGPoint(x: -size.width / 2, y: -size.height / 2),
                    CGPoint(x: size.width / 2, y: -size.height / 2),
                    CGPoint(x: size.width / 2, y: size.height / 2),
                    CGPoint(x: -size.width / 2, y: size.height / 2)
                ].map { $0.applying(transform) }

                for corner in corners {
                    XCTAssertEqual(abs(corner.x), available.width / 2, accuracy: 0.0001)
                    XCTAssertEqual(abs(corner.y), available.height / 2, accuracy: 0.0001)
                }
            }
        }
    }

    private func isolatedDefaults() throws -> (UserDefaults, String) {
        let domain = "TimerOrientationTests-\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: domain)), domain)
    }
}
