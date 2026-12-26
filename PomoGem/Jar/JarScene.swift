import Combine
import CoreMotion
@preconcurrency import SpriteKit
import UIKit

struct JarLandingEvent {
    let pebble: PebbleDescriptor
    let impactSpeed: CGFloat
    let position: CGPoint
}

/// Hit metadata for the latest physical tap. Sparse glass may bounce the
/// nearest gem without claiming a direct hit. Opening its breakdown belongs
/// to the separate, side-effect-free long-press hit test.
struct JarAcceptedTapSelection: Equatable, Sendable {
    let pebbleID: UUID
    let inspectableAggregateID: UUID?
}

/// A band of the stage the settled pile must stay below (round 12, D4):
/// its top over `minX...maxX` (scene x) may reach `ceiling` (scene y, up)
/// at most. The pile scale steps down for it, never below `minimumScale`.
struct JarPileClearance: Equatable {
    let minX: CGFloat
    let maxX: CGFloat
    let ceiling: CGFloat
    let minimumScale: CGFloat
    /// An optional band (the core's name plate) is worth a smaller pile
    /// only when `minimumScale` would really clear it: a pile out of its
    /// reach keeps its size, and the band gives way instead (its label
    /// hides). A required band (the core, the HUD) steps as far as it may.
    var isOptional = false

    /// The core's clearance never takes the gems of a young jar below this
    /// scale (a pile the scale cannot keep down meets the core drawn in
    /// front of it instead).
    static let coreMinimumScale: CGFloat = 2.0
    /// Half the Home HUD's value row, about 200 pt across.
    static let hudHalfWidth: CGFloat = 100
    /// A settled top this far over its ceiling still counts as clear
    /// (the profile rounds to 4 pt).
    static let tolerance: CGFloat = 2

    /// The rung the pile at `scale` should step to so a settled top at
    /// `top` over a floor at `floor` comes under `ceiling` (the pile's
    /// height above the floor follows the scale), never below
    /// `minimumScale`; `nil` when the pile already fits or cannot shrink.
    func steppedScale(current scale: CGFloat, top: CGFloat, floor: CGFloat) -> CGFloat? {
        guard top > ceiling + Self.tolerance, scale > minimumScale + 0.0001 else { return nil }
        let ratio = max(0, ceiling - floor) / max(1, top - floor)
        if isOptional, scale * ratio < minimumScale - 0.0001 { return nil }
        // At least one rung, so a stubborn heap still converges.
        let target = min(scale * ratio, scale / JarScalePolicy.rungRatio)
        return max(minimumScale, JarScalePolicy.rung(atOrBelow: target))
    }

    /// The name plate keeps a young jar's gems at most two rungs (8 %)
    /// smaller than the largest scale.
    static let namePlateMinimumScale: CGFloat = JarScalePolicy.maximumScale / (JarScalePolicy.rungRatio * JarScalePolicy.rungRatio)

    /// Whether the pile would still fit at `grown` (the next rungs up).
    func fits(top: CGFloat, floor: CGFloat, current scale: CGFloat, grown: CGFloat) -> Bool {
        guard top > floor else { return true }
        return floor + (top - floor) * grown / max(scale, 0.0001) <= ceiling
    }
}

enum JarCapacityEvent {
    case approachingBake(
        physicalCount: Int,
        occupancyPercent: Int,
        remainingPercent: Int
    )
    case bakeStarted(JarBakeRequest)
    case bakeCompleted(JarBakeRequest)
    case layersCompacted(layerCount: Int, scale: CGFloat)
    case hardLimitReached(physicalCount: Int, queuedDrops: Int)
}

/// The live, touchable bottle. Persistence remains outside SpriteKit and is bridged by
/// the aggregate callbacks, so removal and model insertion can be committed by Home.
@MainActor
final class JarScene: SKScene, SKPhysicsContactDelegate, ObservableObject {
    var onLanding: ((JarLandingEvent) -> Void)?
    var onTimeFusionFormed: ((TimeFusionTransition) -> Void)?
    private(set) var timeFusionSnapshot: TimeFusionSnapshot?
    private var timeFusionColorMix: [StratumColorFraction] = []
    private var timeFusionSubjectMix: [AggregateSubjectFraction] = []
    private var pendingTimeContributions: [UUID: Int] = [:]
    private var absorbedTimeSessionIDs = Set<UUID>()
    private var absorbedTimeSessionOrder: [UUID] = []
    private struct PendingTimeAbsorption {
        weak var pebble: PebbleNode?
        var deadline: TimeInterval
        let transition: TimeFusionTransition?
        let generation: Int
    }

    private var pendingTimeAbsorptions: [PendingTimeAbsorption] = []
    private var timeFusionGeneration = 0
    private var timeFusionEpochID: UUID?
    var onAggregateRequested: ((JarAggregateRequest) -> Void)?
    /// Compatibility callback for screens that have not yet adopted the new
    /// AggregatePebble model. Only one persistence callback is invoked.
    var onBakeRequested: ((JarBakeRequest) -> Void)?
    var onCapacityEvent: ((JarCapacityEvent) -> Void)?
    var onIdlePauseChanged: ((Bool) -> Void)?

    var soundEnabled: Bool {
        get { soundSynth.isEnabled }
        set { soundSynth.isEnabled = newValue }
    }

    var hapticsEnabled: Bool {
        get { haptics.isEnabled }
        set { haptics.isEnabled = newValue }
    }

    var rareRewardMode: RareRewardMode = .standard {
        didSet {
            guard rareRewardMode != oldValue else { return }
            requestRedraw()
            livePebbles.forEach { $0.setRareRewardMode(rareRewardMode) }
            for index in dropQueue.indices {
                dropQueue[index].needsSpecialAnticipation = shouldShowSpecialAnticipation(
                    for: dropQueue[index].descriptor
                )
            }
            if !rareRewardMode.usesEnhancedPresentation {
                for effectName in ["//ambient.twinkle", "//drop.anticipation.rare"] {
                    worldNode.enumerateChildNodes(withName: effectName) { node, _ in
                        node.removeFromParent()
                    }
                }
            }
        }
    }

    var soundVolume: Float {
        get { soundSynth.masterVolume }
        set { soundSynth.masterVolume = newValue }
    }

    /// Reduces decorative effects while preserving the jar's physical gem
    /// interactions, including drops, taps, shakes, and device tilt. One
    /// physical difference (F3, owner ruling 2026-09-27): the re-settle a
    /// turn of the phone wakes runs calm (`isCalmResettleActive`).
    var reduceMotion: Bool = UIAccessibility.isReduceMotionEnabled {
        didSet {
            guard reduceMotion != oldValue else { return }
            requestRedraw()
            allPebbleNodes.forEach { $0.setReduceMotion(reduceMotion) }
            refreshLidPresentation(animated: false)
            // F3: a calm re-settle belongs to Reduce Motion only.
            if !reduceMotion { endCalmResettle() }
            if reduceMotion {
                // Aggregation source nodes leave `livePebbles` before their
                // decorative move/fade starts. Complete that transaction once
                // while the resulting gem keeps its normal birth impulse.
                if let activeBakeToken = activeBake?.token {
                    completeActiveBake(token: activeBakeToken)
                }
                updateOpticalTilt(horizontal: 0)
                cameraNode.removeAction(forKey: ActionKey.cameraShake)
                cameraNode.position = cameraRestPosition
                worldNode.enumerateChildNodes(withName: "//ambient.twinkle") { node, _ in
                    node.removeFromParent()
                }
                for effectName in [
                    "//drop.dust",
                    "//drop.spark",
                    "//drop.anticipation",
                    "//drop.anticipation.rare",
                    "//obstacle.fusion"
                ] {
                    worldNode.enumerateChildNodes(withName: effectName) { node, _ in
                        node.removeFromParent()
                    }
                }
            }
        }
    }

    /// 演出の強さ (D17, §7.6): the device-local preference. What the jar
    /// shows is `effects` — Reduce Motion implies 控えめ. A change only
    /// redraws the light; it never wakes the physics.
    var effectsIntensity: JarEffectsIntensity = .standard {
        didSet {
            guard effectsIntensity != oldValue else { return }
            requestRedraw()
            allPebbleNodes.forEach { $0.setEffectsIntensity(effectsIntensity) }
            if !effects.allowsSpontaneousTwinkle {
                worldNode.enumerateChildNodes(withName: "//ambient.twinkle") { node, _ in
                    node.removeFromParent()
                }
            }
        }
    }

    /// What the jar shows: the preference, or 控えめ under Reduce Motion.
    var effects: JarEffectsIntensity {
        .resolved(preference: effectsIntensity, reduceMotion: reduceMotion)
    }

    /// Pro (D21): every crystal's copper tag carries its month ("2026.9")
    /// under the count. Nothing else about a crystal depends on Pro.
    var showsMonthLabels = false {
        didSet {
            // Home assigns it on every base-layer sync; only a change is
            // drawn (launch-perf (b)).
            guard showsMonthLabels != oldValue else { return }
            renderBaseLayers()
            allPebbleNodes.forEach { $0.setMonthEngraving(showsMonthLabels) }
        }
    }

    private enum DropOrigin {
        case interior
        case sceneTop
    }

    private enum CompletionEntryPhysics {
        // JarPhysicsCategory occupies bits 0...2. The mouth's containment
        // edge accepts ordinary pebbles only, allowing this body to enter.
        static let category: UInt32 = 1 << 3
        /// The entry gravity field's category (fields have their own bit
        /// space, matched against each body's `fieldBitMask`).
        static let fieldCategory: UInt32 = 1 << 0
        /// A gem that entered into gems pressed against the cap (the phone
        /// upside down) passes them for at most this long before it joins
        /// ordinary collisions anyway.
        static let clearingTimeout: TimeInterval = 1.5
        /// A gem waiting at the mouth (`EntryPhase.heldAtMouth`) lands
        /// after this long there, so Home's receipt, the completion drop's
        /// guard and the onboarding trial never wait on a pile that may
        /// lie across the mouth for as long as the phone is held sideways.
        /// It keeps waiting at the mouth until there is room.
        static let heldLandingDelay: TimeInterval = 1.5
        /// Two bodies closer than the sum of their radii minus this overlap.
        static let overlapTolerance: CGFloat = 0.5
    }

    /// F3 entry ritual (Docs/JarOrientationGravity.md): a new gem always
    /// enters through the mouth under the jar's own downward gravity (the
    /// entry field), whatever the phone's pose, and only then follows the
    /// phone's gravity. Above the collar a completion drop ignores walls
    /// and gems and is held in the neck, so a sideways or upward gravity can
    /// neither carry it past the neck nor lift it back out.
    private enum EntryPhase: Equatable {
        /// Above the copper collar (a completion drop from the scene top).
        case throughMouth
        /// Inside the walls but overlapping gems that the gravity presses
        /// against the cap (`JarGravityMapping.pullsTowardTheMouth`): it
        /// passes them under the entry gravity until it is clear, the
        /// gravity turns away from the mouth, or `clearingTimeout`. Under
        /// any other gravity a new gem that overlaps the pile joins it at
        /// once, as before F3 — except a pile leaning on a wall, which a
        /// gem waits on (`heldAtMouth`).
        case clearingPile(since: TimeInterval)
        /// Review S2 (2026-09-29): held sideways (the gravity neither on
        /// the floor nor toward the mouth), a crowded pile lies against the
        /// lower wall and across the mouth. A gem joining it there would
        /// start deep inside several gems, and the solver would throw one
        /// of them out past the cap. The gem waits in the neck instead,
        /// resting on the gems under the mouth (no collisions, no gravity),
        /// until there is room where it would join; it lands there after
        /// `CompletionEntryPhysics.heldLandingDelay`. It enters through the
        /// mouth as always.
        case heldAtMouth(since: TimeInterval)

        /// Whether the gem is still above the collar, in the neck.
        var isInTheNeck: Bool {
            switch self {
            case .throughMouth, .heldAtMouth: true
            case .clearingPile: false
            }
        }
    }

    private struct QueuedDrop {
        let descriptor: PebbleDescriptor
        let horizontalUnit: CGFloat
        let origin: DropOrigin
        var readyUptime: TimeInterval
        var needsSpecialAnticipation: Bool
    }

    private struct CompletionDropTracking {
        let pebbleID: UUID
        var startY: CGFloat
    }

    private struct ActiveBake {
        let token: UUID
        let request: JarBakeRequest
        let sourceNodes: [PebbleNode]
        let formationPoint: CGPoint
        /// Capture the owner at the transaction boundary. Home may disappear
        /// and clear the public callback while the formation animation is
        /// running; resolving the property again at completion would silently
        /// lose the only persistence request after source nodes are removed.
        let persistenceHandler: (JarBakeRequest) -> Void
    }

    private enum ActionKey {
        static let cameraShake = "jar.cameraShake"
        static let tapCaustic = "jar.tapCaustic"
        static let tapSpecular = "jar.tapSpecular"
        static let reducedMotionHighlight = "jar.reducedMotionHighlight"
        static let pileGlowShape = "jar.pileGlow.shape"
        static let pileGlowVisibility = "jar.pileGlow.visibility"
        static let glassCrossfade = "jar.glass.crossfade"
    }

    /// A tap launches one primary gem and lets SpriteKit transfer that motion
    /// through real body-to-body contacts. Keeping the launch bounded here
    /// avoids turning a full jar into an expensive all-body animation.
    private enum TapResponse {
        static let cooldown: TimeInterval = 0.68
        static let aggregateInspectionHitPadding: CGFloat = 8
        static let minimumInfluenceRadius: CGFloat = 64
        static let maximumInfluenceRadius: CGFloat = 104
        static let influenceRadiusFraction: CGFloat = 0.28
        static let minimumLocalStrength: CGFloat = 0.04
        /// The closest physical gem must always own a readable response. This
        /// also makes taps on sparse glass tolerant of small view/scene drift.
        static let minimumPrimaryStrength: CGFloat = 0.78
        static let maximumVerticalVelocity = JarTapLaunchPolicy.maximumVerticalVelocity
        static let maximumHorizontalVelocity = JarTapLaunchPolicy.maximumHorizontalVelocity
        static let maximumAngularVelocity: CGFloat = 5.4
        static let maximumLaunchClearance: CGFloat = 3
        static let launchClearanceRadiusFraction: CGFloat = 0.22
        static let returnDelay = JarTapLaunchPolicy.flightDuration
        static let flightDamping: CGFloat = 0.025
        static let settlingDamping: CGFloat = 0.16
        static let restoreDampingDelay: TimeInterval = 0.30
        // A floor contact can consume the first assigned velocity. Reassert it
        // only long enough to wake the primary body; after that, never overwrite
        // SpriteKit's collision result.
        static let reinforcementFrameCount = 3
        /// Wall-clock timers advance even when a busy main thread presents
        /// fewer physics frames. Keep the upward phase open for enough actual
        /// simulated frames to cover the three-diameter free-flight target.
        static let minimumFlightFrameCount = 20
        static let returnFrameRetryDelay: TimeInterval = 0.05
        static let maximumReturnFrameDeferrals = 20
        static let fullEnergyBodyCount: CGFloat = 18
        static let minimumCrowdEnergyScale: CGFloat = 0.55
        static let causticRadius: CGFloat = 28
    }

    private struct TapKick {
        let velocity: CGVector
        let angularVelocity: CGFloat
    }

    private struct LocalTapImpact {
        let pebble: PebbleNode
        let strength: CGFloat
        let horizontalDirection: CGFloat
    }

    private struct PendingTapKick {
        let sequence: UInt64
        let kicks: [UUID: TapKick]
        var remainingReinforcementFrames: Int
        var remainingFlightFrames: Int
    }

    private struct ActiveTapMotion {
        let sequence: UInt64
        let pebbleID: UUID
        /// The launch's "up" (against gravity when the tap landed); its
        /// return pushes back along it.
        let up: CGVector
    }

    private let soundSynth: SoundSynth
    private let haptics: Haptics
    private let worldNode = SKNode()
    private let jarShadowNode = SKShapeNode()
    private let backGlassNode = SKShapeNode()
    private let mouthDepthNode = SKShapeNode()
    private let glassNode = SKShapeNode()
    private let reducedMotionHighlightNode = SKShapeNode()
    private let rimNode = SKShapeNode()
    private let innerRimNode = SKShapeNode()
    /// A clear, seated lid makes the mouth's existing containment visible.
    /// Only a new gem passing through the neck opens its presentation.
    private let lidNode = SKNode()
    private let lidFaceNode = SKShapeNode()
    private let lidEdgeNode = SKShapeNode()
    private let lidReflectionNode = SKShapeNode()
    private let lidGripNode = SKShapeNode()
    private var lidIsOpen = false
    private let tapCausticNode = SKShapeNode()
    /// Glass v2: moving additive highlights (reflection bands, shoulder
    /// light) over the pre-rendered front glass; ±6 pt with tilt.
    private let glassHighlightNode = SKSpriteNode()
    /// launch-perf (a): plain glass (a faint tint and the outline) shown
    /// until the presented size's glass textures are baked off the main
    /// thread; they then cross-fade in (`glassCrossfadeDuration`).
    private let glassPlaceholderNode = SKShapeNode()
    /// Copper neck collar: three pre-rendered tilt states (−1, 0, +1) of
    /// which at most two are visible at once.
    private let collarNode = SKNode()
    private let collarCenterNode = SKSpriteNode()
    private let collarLeftNode = SKSpriteNode()
    private let collarRightNode = SKSpriteNode()
    /// Long-term milestone traces engraved on the collar (0…6), mirrored
    /// from the Home presence state. Presentation only.
    var milestoneTraceCount = 0 {
        didSet {
            let clamped = min(max(milestoneTraceCount, 0), 6)
            if clamped != milestoneTraceCount { milestoneTraceCount = clamped; return }
            if oldValue != milestoneTraceCount { rebuildCollar() }
        }
    }
    /// Warm pool of light on the jar floor; shared halo texture, additive.
    private let floorGlowNode = SKSpriteNode(texture: GemArtwork.poolTexture)
    /// One sprite of light that the whole pile casts into the lower jar
    /// (weighted pile colour mixed 50:50 with #FF9E6B, additive).
    private let pileGlowNode = SKSpriteNode(texture: GemArtwork.poolTexture)
    /// The light's fade before the SKView's edge (round 13): one shader for
    /// every node of this scene that can reach past the bottle.
    let lightEdgeFade = JarLightEdgeFade()
    private var pileGlowBaseAlpha: CGFloat = 0
    private var pileGlowIsFadingOut = false
    /// Only gems that have moved need to establish rest again. Restored
    /// bodies can light the jar immediately; a falling pile cannot briefly
    /// light its old position just because its velocity crosses zero.
    private var movingPileLightIDs: Set<UUID> = []
    private struct PileLightRestObservation {
        let anchor: CGPoint
        let since: TimeInterval
        var lastObservedAt: TimeInterval
    }
    private var pileLightRestObservations: [UUID: PileLightRestObservation] = [:]
    static let pileLightRestDelay: TimeInterval = 0.2
    static let pileLightRestDisplacement: CGFloat = 1
    /// 「積み上がりの光」 as a gem bed: one baked sprite behind the physics
    /// bodies, set from lifetime grams and the lifetime theme mix only.
    private let gemBedNode = SKSpriteNode()
    /// Lifetime gem bed input. Nothing inside the scene (body count,
    /// fusion, obstacles) writes it; only the SwiftUI owner does.
    var gemBed: JarGemBedState? {
        didSet {
            guard oldValue != gemBed else { return }
            refreshGemBed()
        }
    }
    /// Display scale for baked gem textures: SwiftUI's `displayScale`, set
    /// by the owner (Home) before its first restore and by the jar view on
    /// appear; the SKView's window screen is a fallback. Until one reports
    /// it, textures bake at the 3× ceiling so nothing looks soft.
    var artworkScale: CGFloat = PebbleNode.defaultArtworkScale {
        didSet {
            // Assigning inside didSet does not re-enter it, so the clamped
            // value is stored and compared here in one pass.
            let resolved = GemArtwork.renderScale(artworkScale)
            if resolved != artworkScale { artworkScale = resolved }
            if resolved != GemArtwork.renderScale(oldValue) { refreshGemBed() }
        }
    }
    private var lastPileLightRefresh: TimeInterval = -.greatestFiniteMagnitude
    private var reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
    private let wallNode = SKNode()
    private let floorNode = SKNode()
    private let cameraNode = SKCameraNode()
    private let strataRenderer = StrataRenderer()

    private(set) var visualStrata: [JarStratumVisual] = []
    private(set) var bedrock: JarBedrockVisual?
    private(set) var historyDescriptors: [PebbleDescriptor] = []
    /// Device-local distraction history is supplied independently from every
    /// persisted study projection. Rebuilding study bodies preserves it.
    private(set) var screenTimeObstacleUnitCount = 0
    private(set) var isIdlePaused = false
    /// jar-01 (Docs/GemExperienceDesign.md §7.13): whether SpriteKit's render
    /// loop — the SKView's display link — is stopped. True only while the
    /// physics rests in its idle pause and nothing new waits to be drawn.
    /// The scene drives its SKView's `isPaused` itself: `SpriteView` reads
    /// its `isPaused` argument only when it creates the view (measured:
    /// later changes of the argument never reach the SKView).
    private(set) var isRenderLoopPaused = false
    /// Whether the jar wants device motion at the full rate (§7.13) — its
    /// physics is awake, or a tilt (or the first peak of a shake) keeps it
    /// listening closely for a moment. The motion observer follows it and
    /// drops to its idle rate when it turns false.
    let fullRateMotionDemand = CurrentValueSubject<Bool, Never>(true)
    var wantsFullRateMotion: Bool { fullRateMotionDemand.value }
    /// A light-only redraw of the resting jar keeps the render loop running
    /// this long (several frames at 60 or 30 fps).
    nonisolated static let redrawHold: TimeInterval = 0.25
    /// A tilt that moved the light keeps full-rate motion and the render
    /// loop this long after its last step, so a slow, deliberate tilt does
    /// not switch rates between steps.
    nonisolated static let motionWakeHold: TimeInterval = 0.75
    private var redrawUntil: TimeInterval = -.greatestFiniteMagnitude
    private var motionWakeUntil: TimeInterval = -.greatestFiniteMagnitude
    private var isRenderLoopCheckScheduled = false
    private(set) var isBakeInProgress = false
    private(set) var isCapacityReliefActive = false
    private(set) var appliedGravityVector = Constants.Jar.gravityVector
    /// F3: the smoothed sensed reading the gravity is mapped from
    /// (`setGravityReading`); nil when the gravity was set directly
    /// (`setGravityVector`) or reset, which reads as the default gravity.
    private(set) var appliedReading: JarGravityMapping.Reading?
    /// F3 (review S1): the slow pose average of the sensed reading
    /// (`JarTiltMath.poseTimeConstant`, about 1.5 s): the pose a pile
    /// settles under, and what a resting jar compares with it to wake for
    /// a turn. Nil with `appliedReading`.
    private(set) var poseReading: JarGravityMapping.Reading?
    /// What the light follows (scene units, `JarTiltMath.lightFraction`):
    /// the sensed sideways reading, or a directly set gravity's dx.
    private var appliedLightHorizontal: CGFloat = 0
    /// The pose the resting pile settled under: the slow pose average when
    /// it stopped (`.flat` stands for the jar's default gravity). A resting
    /// jar re-settles when the pose average turns away from it
    /// (`JarGravityMapping.needsResettle`).
    private(set) var settledReading: JarGravityMapping.Reading = .flat
    /// The gravity the resting pile settled under.
    private var settledGravityVector = Constants.Jar.gravityVector
    /// F3: which turns give the awake pile its interaction window again
    /// (`JarGravityMapping.Refollow`, review B1): from the pose the jar woke
    /// under, a turn of the phone itself past 15° from the pose last
    /// followed, and only as far as the phone turns — so neither the idle
    /// settle nor the hard stop freezes a pile in mid-flight after a
    /// deliberate turn, and a swaying hand never keeps the jar awake.
    private var refollow = JarGravityMapping.Refollow(wakePose: .flat)
    /// F3 (review B2): whether the app is active (`JarSpriteView` sets it
    /// from its scene phase before it stops or starts motion). While it is
    /// not, the SKView does not step the scene, so a reset of the gravity
    /// never opens an interaction window whose deadlines would run out
    /// unseen; the pile finishes its move through the ordinary idle
    /// lifecycle once the app is back.
    var hostIsActive = true
    /// The gravity the bodies rest under: the settled one while the jar
    /// rests (a stopped motion observer resets the live gravity without
    /// moving the frozen pile), the live one while it is awake. Share
    /// snapshots judge support by it.
    var pileGravityVector: CGVector {
        isIdlePaused ? settledGravityVector : appliedGravityVector
    }
    /// Whether the bodies rest on the floor (heaped toward the lower side
    /// at most), not against a wall or the cap:
    /// `JarGravityMapping.restsOnTheFloor` of `pileGravityVector`, within
    /// 30° of the jar's own down. An awake pile that has been under a
    /// gravity off the floor since it last rested (`awakePileLeftTheFloor`)
    /// does not rest on the floor until it rests again, whatever the live
    /// gravity says: a sheet covering Home resets the gravity to the jar's
    /// own down while that pile still lies against a wall or the cap, or is
    /// falling back from it. The share card goes by it (the pile light by
    /// `pileGravityVector` alone, so it moves with the gravity, animated).
    var pileRestsOnTheFloor: Bool {
        if isIdlePaused { return JarGravityMapping.restsOnTheFloor(settledGravityVector) }
        return !awakePileLeftTheFloor && JarGravityMapping.restsOnTheFloor(appliedGravityVector)
    }
    /// F3: the awake pile has been under a gravity off the floor (or woke
    /// from a pose off the floor) since it last rested, so its bodies may
    /// still lie against a wall or the cap, or be on their way back, even
    /// after the live gravity returned to the floor. Cleared when the pile
    /// rests (the settled gravity decides then) and by a restore (its rows
    /// start on the floor).
    private var awakePileLeftTheFloor = false
    /// Gems still in their entry ritual, by phase (F3).
    private var enteringPhases: [UUID: EntryPhase] = [:]
    /// Gems that joined the pile at the cap by `clearingTimeout`, still
    /// overlapping it (Debug reviews and tests).
    private(set) var entryClearingTimeoutCount = 0
    /// The jar's own gravity for gems entering through the mouth: a linear
    /// gravity field (the same units and integration as the physics
    /// world's gravity) acting only on bodies whose `fieldBitMask` carries
    /// `CompletionEntryPhysics.fieldCategory`.
    private let entryGravityField: SKFieldNode = {
        let field = SKFieldNode.linearGravityField(withVector: vector_float3(
            Float(Constants.Jar.gravityVector.dx),
            Float(Constants.Jar.gravityVector.dy),
            0
        ))
        field.name = "jar.entry.gravity"
        field.categoryBitMask = CompletionEntryPhysics.fieldCategory
        return field
    }()
    /// The scene time of the latest `update(_:)` (the landing fallback and
    /// the entry ritual's timeout use it; a paused scene does not advance).
    private var lastSceneUpdateTime: TimeInterval = 0
    /// `interactionClock` at the latest `update(_:)` (review B2).
    private var lastSceneUpdateUptime: TimeInterval?
    /// A gap longer than this (seconds) between two frames means the scene
    /// was not stepping (the app inactive or in the background, the view
    /// off screen, a stalled main thread), not a slow frame: the time does
    /// not count toward any deadline (`shiftDeadlinesOverASteppingGap`).
    static let steppingGap: TimeInterval = 0.25
    /// When each new, not yet landed gem was first seen slow (F3 landing
    /// fallback).
    private var slowNewGemSince: [UUID: TimeInterval] = [:]
    /// A new gem slower than this (pt/s) for `restingLandingDelay` of scene
    /// time has come to rest and lands, contact or not.
    static let restingLandingSpeed: CGFloat = 12
    static let restingLandingDelay: TimeInterval = 0.2
    /// Height profile of the settled pile: the top (scene y, 4 pt steps; 0
    /// when empty) of the resting bodies over each of `pileProfileBinCount`
    /// equal columns of the scene width. Refreshed with the pile light
    /// (every 0.5 s while awake) and when the scene settles; falling or
    /// fast bodies are ignored, so SwiftUI layers outside the scene (the
    /// time core's labels) never follow a drop or a bounce.
    @Published private(set) var settledPileProfile: [CGFloat] = []
    static let pileProfileBinCount = 12
    /// Bodies slower than this (pt/s) count as resting for the profile.
    static let pileProfileRestingSpeed: CGFloat = 24
    /// F3 (owner ruling 2026-09-27; review F2/F5, 2026-09-29): the same
    /// resting bodies as the profile, each as its circle (scene points, y
    /// up, rounded to 1 pt). A pile held upside down rests against the cap,
    /// where the profile's column tops cannot tell it from a tall upright
    /// one. Home strengthens its HUD's ink scrim, and draws the 「N巡」 pill
    /// in front of the scene, while one of these circles meets their frame
    /// (`JarHUDScrimPolicy`), and the time core's labels judge a pile that
    /// does not stand upright by them (`settledPileTop(minX:maxX:below:)`).
    @Published private(set) var settledPileBodies: [JarHUDScrimPolicy.Body] = []
    /// Whether the settled pile stands upright (`JarGravityMapping
    /// .standsUpright` of `pileGravityVector` when it was published): its
    /// column profile is then its height over the floor.
    private(set) var settledPileStandsUpright = true

    /// The bounds of `settledPileBodies` (rounded out to 4 pt), or nil
    /// when none rests.
    var settledPileBounds: CGRect? {
        guard !settledPileBodies.isEmpty else { return nil }
        var bounds = CGRect.null
        for body in settledPileBodies {
            bounds = bounds.union(CGRect(
                x: body.center.x - body.radius,
                y: body.center.y - body.radius,
                width: body.radius * 2,
                height: body.radius * 2
            ))
        }
        let minX = (bounds.minX / 4).rounded(.down) * 4
        let minY = (bounds.minY / 4).rounded(.down) * 4
        let maxX = (bounds.maxX / 4).rounded(.up) * 4
        let maxY = (bounds.maxY / 4).rounded(.up) * 4
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Highest settled body over the horizontal span `minX...maxX` (scene
    /// coordinates), or 0 when that span is clear.
    func settledPileTop(minX: CGFloat, maxX: CGFloat) -> CGFloat {
        guard !settledPileProfile.isEmpty, size.width > 0,
              minX.isFinite, maxX.isFinite
        else { return 0 }
        let binWidth = size.width / CGFloat(settledPileProfile.count)
        let first = max(0, Int(min(max(minX, 0), size.width) / binWidth))
        let last = min(settledPileProfile.count - 1, Int(min(max(maxX, 0), size.width) / binWidth))
        guard first <= last else { return 0 }
        return settledPileProfile[first ... last].max() ?? 0
    }

    /// Review F5: the settled pile's top over `minX...maxX` for something
    /// whose top edge is at scene y `ceiling` (the time core's label block
    /// or its stone). A pile standing upright is judged by its column
    /// profile, as before (`settledPileTop(minX:maxX:)`). A pile resting
    /// against a wall or the cap is judged body by body: only resting
    /// bodies over the span that reach below `ceiling` count, so a pile at
    /// the cap never hides what lies below it, while one reaching down into
    /// the labels still does.
    func settledPileTop(minX: CGFloat, maxX: CGFloat, below ceiling: CGFloat?) -> CGFloat {
        guard !settledPileStandsUpright, let ceiling, ceiling.isFinite else {
            return settledPileTop(minX: minX, maxX: maxX)
        }
        guard minX.isFinite, maxX.isFinite else { return 0 }
        var top: CGFloat = 0
        for body in settledPileBodies
        where body.center.x + body.radius >= minX
            && body.center.x - body.radius <= maxX
            && body.center.y - body.radius < ceiling {
            top = max(top, (min(body.center.y + body.radius, size.height) / 4).rounded(.up) * 4)
        }
        return top
    }
    /// Observation-only revision for SwiftUI accessibility. The actual source
    /// of truth remains `livePebbles`; consumers read `physicalPebbleCount`
    /// after this revision invalidates their view.
    @Published private(set) var physicalContentRevision: UInt64 = 0

    private var dropQueue: [QueuedDrop] = []
    private var lastSpawnUptime = -Double.greatestFiniteMagnitude
    private var idleSampleStartedAt: TimeInterval?
    private var lastTwinkleUptime = ProcessInfo.processInfo.systemUptime
    private var lastGemTwinkleUptime: TimeInterval = -.greatestFiniteMagnitude
    private var lastGemTwinkleCheck: TimeInterval = -.greatestFiniteMagnitude
    private var gemTwinkleSequence: UInt64 = 0
    private var eventLightCount = 0
    private var lastTapBounceUptime = -Double.greatestFiniteMagnitude
    private(set) var lastAcceptedTapSelection: JarAcceptedTapSelection?
    private var lastShakeUptime = -Double.greatestFiniteMagnitude
    private var interactionMotionWindow: JarInteractionMotionWindow? {
        didSet {
            // A calm re-settle lives only as long as its window, and so
            // does a shake's claim on the pile.
            if interactionMotionWindow == nil {
                endCalmResettle()
                isShakenPileSettling = false
            }
        }
    }
    /// F3, Reduce Motion (Docs/JarOrientationGravity.md, owner ruling
    /// 2026-09-27): the open window is a turn's calm re-settle. The physics
    /// is kept — a sideways phone still piles sideways — but the resting
    /// pile carries `Constants.Jar.calmResettleLinearDamping` and
    /// `calmResettleAngularDamping` for the window — damping only (owner
    /// ruling 2026-09-29): friction and contacts are untouched — so nothing
    /// bounces, and the re-settle adds no light or effect. It ends when the
    /// window does (rest, hard stop, restore, a covered Home), when a tap,
    /// shake, VoiceOver action or drag opens a window of its own, or when
    /// Reduce Motion turns off; the pile then gets its ordinary damping
    /// back (the resting damping once it rests).
    private(set) var isCalmResettleActive = false
    /// F3, Reduce Motion: a shake threw the pile in the open window. Until
    /// that pile rests (the window ends), a turn — a shaking wrist turns the
    /// phone too — re-settles it with the ordinary damping and never starts
    /// a calm re-settle, so the shake behaves as it always has. Cleared with
    /// the window.
    private var isShakenPileSettling = false
    private var pendingTapKick: PendingTapKick?
    private var activeTapMotion: ActiveTapMotion?
    private var tapPresentationStartPositions: [UUID: CGPoint] = [:]
    private var tapPresentationPrimaryID: UUID?
    private(set) var tapPresentationSequence: UInt64 = 0
    private(set) var tapPresentationMaximumRise: CGFloat = 0
    private(set) var tapPresentationMaximumDisplacement: CGFloat = 0
    private(set) var tapPresentationMovedSecondaryCount = 0
    private var aboveEntryPebbleIDs = Set<UUID>()
    private var completionDropTracking: CompletionDropTracking?
    /// Onboarding's trial gem while it glides down its arc (walk-std-12),
    /// and how long the arc takes.
    private var trialDrop: (id: UUID, duration: TimeInterval)?
    /// Retain the last presented completion's evidence after a history refresh.
    /// Ordinary additions and restored bodies never advance this sequence.
    private(set) var completionDropSequence: UInt64 = 0
    private(set) var completionDropMaximumFall: CGFloat = 0
    private(set) var completionDropHasLanded = false
    private var lastSecondarySoundUptime = -Double.greatestFiniteMagnitude
    private var lastSecondaryHapticUptime = -Double.greatestFiniteMagnitude
    private var nudgeRateLimiter = JarGestureRateLimiter()
    private var interactionCollisionBudget = JarInteractionCollisionBudget()
    private var mutedLandingIDs = Set<UUID>()
    private var acceptedPebbleIDs = Set<UUID>()
    private var persistedBakedPebbleIDs = Set<UUID>()
    private var persistedStratumIDs = Set<UUID>()
    private var installedHistoryIDs = Set<UUID>()
    private var activeBake: ActiveBake?
    /// A failed save must remain a stable, user-retryable state. Aggregate ids
    /// are deterministic for their ten sources, so suppressing the id prevents
    /// the next frame from recreating the exact failed transaction.
    private var suspendedAggregateIDs = Set<UUID>()
    private var hasReportedHardLimit = false
    private var reduceMotionObserver: NSObjectProtocol?
    private var reduceTransparencyObserver: NSObjectProtocol?
    private var differentiateWithoutColorObserver: NSObjectProtocol?
    private var increasedContrastObserver: NSObjectProtocol?
    private var transientMotionGate = JarTransientMotionGate()
    private var sensorySequence: UInt64 = 0
    private(set) var opticalTiltFraction: CGFloat = 0
    private var lastPublishedPhysicalPebbleCount = 0
    private var lastPublishedHasStudyGems = false
    private var earlyEffortSpotlightIDs = Set<UUID>()
    private var nextStackingIndex = 0

    private var outerJarRect: CGRect {
        Self.outerJarRect(sceneSize: size)
    }

    private var interiorRect: CGRect {
        Self.interiorRect(sceneSize: size)
    }

    /// The bottle in scene coordinates (y up) for a scene of `sceneSize`.
    /// SwiftUI layers behind the scene use the same geometry, so light and
    /// labels line up with the physics walls.
    nonisolated static func outerJarRect(sceneSize size: CGSize) -> CGRect {
        let jarWidth = Constants.Jar.outerWidth(for: size.width)
        let jarHeight = min(Constants.Jar.height, max(size.height, 1))
        return CGRect(
            x: (size.width - jarWidth) / 2,
            y: max((size.height - jarHeight) / 2, 0),
            width: jarWidth,
            height: jarHeight
        )
    }

    /// The physics interior (walls and floor) in scene coordinates (y up).
    nonisolated static func interiorRect(sceneSize size: CGSize) -> CGRect {
        let outer = outerJarRect(sceneSize: size)
        return CGRect(
            x: outer.minX + Constants.Jar.wallInset,
            y: outer.minY + Constants.Jar.floorInset,
            width: max(outer.width - Constants.Jar.wallInset * 2, 1),
            height: max(
                outer.height - Constants.Jar.floorInset - Constants.Jar.wallInset,
                1
            )
        )
    }

    /// Top edge of the gem bed measured from the top of a stage of
    /// `stageSize` (SwiftUI, y down), or the floor when there is no bed.
    nonisolated static func gemBedTopFromStageTop(stageSize: CGSize, bed: JarGemBedState?) -> CGFloat {
        let interior = interiorRect(sceneSize: stageSize)
        let bedHeight = bed.map { $0.height(interiorHeight: interior.height) } ?? 0
        return stageSize.height - (interior.minY + bedHeight)
    }

    private var currentFloorY: CGFloat {
        interiorRect.minY
    }

    private var shoulderStartY: CGFloat {
        interiorRect.maxY - min(46, outerJarRect.height * 0.115)
    }

    private var neckBaseY: CGFloat {
        interiorRect.maxY - min(16, outerJarRect.height * 0.04)
    }

    private var neckInset: CGFloat {
        Self.neckInset(jarWidth: outerJarRect.width)
    }

    private var neckInteriorMinX: CGFloat {
        outerJarRect.minX + neckInset + Constants.Jar.wallInset
    }

    private var neckInteriorMaxX: CGFloat {
        outerJarRect.maxX - neckInset - Constants.Jar.wallInset
    }

    var cameraRestPosition: CGPoint {
        CGPoint(x: size.width / 2, y: size.height / 2)
    }

    private var livePebbles: [PebbleNode] {
        worldNode.children.compactMap { child in
            guard let pebble = child as? PebbleNode, !pebble.isRemovedForBake else { return nil }
            return pebble
        }
    }

    /// Includes source stones that have crossed the aggregation transaction
    /// boundary and no longer participate in live counts or physics.
    private var allPebbleNodes: [PebbleNode] {
        worldNode.children.compactMap { $0 as? PebbleNode }
    }

    private var bakeEligiblePebbles: [PebbleNode] {
        livePebbles.filter { $0.descriptor.participatesInBake }
    }

    /// Capacity counts the bodies at their own radii: the jar-wide scale
    /// (D4) is presentation only and never moves a fusion threshold.
    private var bakeEligibleRadii: [Double] {
        bakeEligiblePebbles.map { Double($0.localRadius) }
    }

    var physicalPebbleCount: Int { livePebbles.count }
    var screenTimeObstaclePhysicalCount: Int {
        livePebbles.filter { $0.descriptor.isScreenTimeObstacle }.count
    }
    var screenTimeObstacleAccessibilityDescription: String? {
        guard screenTimeObstacleUnitCount > 0 else { return nil }
        // l10n: VoiceOver's jar value (Docs/Localization.md), one key per
        // count so each takes its plural form; the black stones' rendering is
        // untouched (BRIEF rule 12).
        let stones = String(localized: "寄り道の黒い石\(screenTimeObstaclePhysicalCount)個", table: "Jar",
                            comment: "VoiceOver, the jar's black stones (time on apps the person wants to use less): how many stones")
        let units = String(localized: "10分の石\(screenTimeObstacleUnitCount)個分", table: "Jar",
                           comment: "VoiceOver, the jar's black stones: how many 10-minute stones they stand for (follows the stone count)")
        return SentenceText.join([
            String(localized: "\(stones)、\(units)。", table: "Jar",
                   comment: "VoiceOver, the jar's black stones: the stone count, then the 10-minute stones they stand for. en: '%1$@, %2$@.'"),
            String(localized: "勉強の積み上げには含まれません", table: "Jar",
                   comment: "VoiceOver, the jar's black stones, last sentence (no final period): they never count toward study")
        ])
    }
    private var studyPhysicalBodyCount: Int {
        livePebbles.filter { !$0.descriptor.isScreenTimeObstacle }.count
    }
    /// The gems device motion is for — study gems (and the tutorial's
    /// stand-in). Black stones or milestone stones alone never keep the
    /// sensor on.
    var hasStudyGems: Bool {
        containsStudyGems(in: livePebbles)
    }

    private func containsStudyGems(in pebbles: [PebbleNode]) -> Bool {
        pebbles.contains {
            !$0.descriptor.isScreenTimeObstacle && !$0.descriptor.isAchievement
        }
    }
    var physicalAggregateCount: Int { livePebbles.filter { $0.descriptor.isAggregate }.count }
    var representedPebbleCount: Int {
        livePebbles.filter { !$0.descriptor.isScreenTimeObstacle }.reduce(0) {
            $0 + ($1.descriptor.aggregate?.pebbleCount ?? ($1.descriptor.isAchievement ? 0 : 1))
        }
    }
    var queuedDropCount: Int { dropQueue.count }
    var hasCompletionDropInFlight: Bool {
        dropQueue.contains { $0.origin == .sceneTop }
            || livePebbles.contains {
                aboveEntryPebbleIDs.contains($0.descriptor.id) && !$0.hasLanded
            }
    }

    func hasLandedPebble(withID id: UUID) -> Bool {
        absorbedTimeSessionIDs.contains(id)
            || livePebbles.contains { $0.descriptor.id == id && $0.hasLanded }
    }

    /// Installs an authoritative, already-landed time total. Pending receipts
    /// are explicitly excluded by Home and may contribute once, on landing.
    /// Storage aggregates remain history indexes and never enter this scene.
    func configureTimeFusion(
        totalGrams: Int,
        colorMix: [StratumColorFraction],
        subjectMix: [AggregateSubjectFraction] = [],
        pendingContributions: [UUID: Int] = [:],
        epochID: UUID? = nil
    ) {
        let enteringTimeMode = timeFusionSnapshot == nil
        let epochChanged = !enteringTimeMode && timeFusionEpochID != epochID
        let resetToEmpty = (timeFusionSnapshot?.totalGrams ?? 0) > 0
            && totalGrams == 0 && pendingContributions.isEmpty
        if epochChanged || resetToEmpty {
            timeFusionGeneration &+= 1
            pendingTimeAbsorptions.removeAll()
            absorbedTimeSessionIDs.removeAll()
            absorbedTimeSessionOrder.removeAll()
            let obsoleteIDs = Set(dropQueue.map { $0.descriptor.id })
                .union(livePebbles.filter { !$0.descriptor.isScreenTimeObstacle }.map { $0.descriptor.id })
            dropQueue.removeAll()
            livePebbles.filter { !$0.descriptor.isScreenTimeObstacle }.forEach { $0.removeFromParent() }
            acceptedPebbleIDs.subtract(obsoleteIDs)
            aboveEntryPebbleIDs.removeAll()
            enteringPhases.removeAll()
            slowNewGemSince.removeAll()
            completionDropTracking = nil
            completionDropHasLanded = false
            refreshLidPresentation(animated: false)
        }
        timeFusionEpochID = epochID
        if let previous = timeFusionSnapshot, totalGrams < previous.totalGrams {
            timeFusionGeneration &+= 1
        }
        if enteringTimeMode { cancelActiveBakeForRestore() }
        timeFusionSnapshot = TimeFusionPolicy.snapshot(totalGrams: totalGrams)
        timeFusionColorMix = colorMix
        timeFusionSubjectMix = subjectMix
        pendingTimeContributions = pendingContributions.filter {
            $0.value > 0 && !absorbedTimeSessionIDs.contains($0.key)
        }
        if totalGrams == 0, pendingContributions.isEmpty {
            absorbedTimeSessionIDs.removeAll()
            absorbedTimeSessionOrder.removeAll()
        }
        if enteringTimeMode {
            for node in livePebbles where !node.descriptor.isAchievement
                && !node.descriptor.isTutorial && !node.descriptor.isScreenTimeObstacle {
                node.removeFromParent()
            }
            acceptedPebbleIDs.subtract(installedHistoryIDs)
            persistedBakedPebbleIDs.removeAll()
            persistedStratumIDs.removeAll()
        }
        refreshTimeFusionBodies()
        if enteringTimeMode { publishPhysicalContentChangeIfNeeded(force: true) }
    }

    private func refreshTimeFusionBodies() {
        guard let snapshot = timeFusionSnapshot else { return }
        historyDescriptors = snapshot.visibleCrystals.map {
            PebbleDescriptor.timeProjection(
                unit: $0, colorMix: timeFusionColorMix, subjectMix: timeFusionSubjectMix
            )
        }
        if snapshot.remainderGrams > 0 {
            historyDescriptors.append(PebbleDescriptor.timeRemainder(
                grams: snapshot.remainderGrams,
                colorMix: timeFusionColorMix, subjectMix: timeFusionSubjectMix
            ))
        }
        if synchronizeHistoryBodies() { resumeSimulation() }
    }

    private func absorbTimeLanding(_ pebble: PebbleNode) {
        let descriptor = pebble.descriptor
        guard let previous = timeFusionSnapshot,
              !descriptor.isTimeProjection, !descriptor.isAchievement,
              !descriptor.isTutorial, !descriptor.isScreenTimeObstacle,
              !descriptor.isAggregate,
              absorbedTimeSessionIDs.insert(descriptor.id).inserted
        else { return }
        absorbedTimeSessionOrder.append(descriptor.id)
        // These IDs bridge a short animation to Home's persisted receipt, not
        // a second lifetime history index. Keep recent landings bounded.
        if absorbedTimeSessionOrder.count > 512 {
            let expired = absorbedTimeSessionOrder.removeFirst()
            absorbedTimeSessionIDs.remove(expired)
            acceptedPebbleIDs.remove(expired)
        }
        let contribution = pendingTimeContributions.removeValue(forKey: descriptor.id) ?? 0
        let next = NonnegativeIntPolicy.sum([previous.totalGrams, contribution])
        timeFusionSnapshot = TimeFusionPolicy.snapshot(totalGrams: next)
        let transition = TimeFusionPolicy.transition(from: previous.totalGrams, to: next)
        // Never replace a physics body inside its contact callback. Keep the
        // landed gem for the same short beat, but make its removal part of
        // the scene update even if presentation actions are interrupted.
        pendingTimeAbsorptions.append(PendingTimeAbsorption(
            pebble: pebble,
            deadline: lastSceneUpdateTime + (reduceMotion ? 0.01 : 0.22),
            transition: transition,
            generation: timeFusionGeneration
        ))
    }

    private func finishTimeAbsorptions(at currentTime: TimeInterval) {
        guard !pendingTimeAbsorptions.isEmpty else { return }
        let ready = pendingTimeAbsorptions.filter { $0.deadline <= currentTime }
        guard !ready.isEmpty else { return }
        pendingTimeAbsorptions.removeAll { $0.deadline <= currentTime }
        for landing in ready { landing.pebble?.removeFromParent() }
        refreshTimeFusionBodies()
        for landing in ready {
            guard let transition = landing.transition, landing.generation == timeFusionGeneration,
                  (timeFusionSnapshot?.totalGrams ?? 0) >= transition.afterGrams
            else { continue }
            if let formed = livePebbles.first(where: {
                $0.descriptor.isTimeProjection
                    && $0.descriptor.aggregateLevel == transition.destinationLevel
            }) {
                presentFusionFinale(for: formed)
            }
            onTimeFusionFormed?(transition)
        }
        resumeSimulation()
    }

    /// Establishes a quiet baseline when Home loads its device-local ledger.
    /// Calling this with zero is the explicit obstacle-reset operation.
    func setScreenTimeObstacles(totalUnits: Int) {
        updateScreenTimeObstacles(totalUnits: totalUnits, animated: false)
    }

    /// Reconcile only the black stream. Decimal carries replace black roots;
    /// they never request a study fusion or issue a study landing callback.
    func updateScreenTimeObstacles(totalUnits: Int, animated: Bool = true) {
        let previousTotal = screenTimeObstacleUnitCount
        screenTimeObstacleUnitCount = max(0, totalUnits)
        let desired = ScreenTimeObstacleProjection.visibleDescriptors(
            totalUnits: screenTimeObstacleUnitCount
        ).map(PebbleDescriptor.init(screenTimeObstacle:))
        let desiredIDs = Set(desired.map(\.id))
        let oldIDs = Set(allPebbleNodes.filter { $0.descriptor.isScreenTimeObstacle }
            .map { $0.descriptor.id })
            .union(dropQueue.filter { $0.descriptor.isScreenTimeObstacle }.map { $0.descriptor.id })
        let removedIDs = oldIDs.subtracting(desiredIDs)
        let removedBodies = livePebbles.filter { removedIDs.contains($0.descriptor.id) }
        if !removedIDs.isEmpty || previousTotal != screenTimeObstacleUnitCount {
            worldNode.children.first { $0.name == "obstacle.fusion" }?.removeFromParent()
        }
        if !removedIDs.isEmpty {
            // A tap's pending impulse must not keep referencing a root that a
            // decimal carry has replaced underneath the gesture.
            if let activeTapMotion, removedIDs.contains(activeTapMotion.pebbleID) {
                finishActiveTapMotion(forceReturn: false)
            }
            dropQueue.removeAll { removedIDs.contains($0.descriptor.id) }
            allPebbleNodes.filter { removedIDs.contains($0.descriptor.id) }
                .forEach { $0.removeFromParent() }
            acceptedPebbleIDs.subtract(removedIDs)
            mutedLandingIDs.subtract(removedIDs)
            aboveEntryPebbleIDs.subtract(removedIDs)
            forgetEntryState(for: removedIDs)
        }

        if !animated || screenTimeObstacleUnitCount < previousTotal {
            let queuedObstacleIDs = Set(dropQueue.filter { $0.descriptor.isScreenTimeObstacle }
                .map { $0.descriptor.id })
            dropQueue.removeAll { $0.descriptor.isScreenTimeObstacle }
            acceptedPebbleIDs.subtract(queuedObstacleIDs)
            mutedLandingIDs.subtract(queuedObstacleIDs)
        }

        let existingIDs = Set(allPebbleNodes.map { $0.descriptor.id })
            .union(dropQueue.map { $0.descriptor.id })
        let additions = desired.filter { !existingIDs.contains($0.id) }
        let shouldDrop = animated && screenTimeObstacleUnitCount > previousTotal
        if shouldDrop {
            let carriedID = presentScreenTimeObstacleCarry(
                removedBodies: removedBodies,
                additions: additions
            )
            for descriptor in additions where descriptor.id != carriedID {
                enqueue(descriptor, delay: 0, origin: .interior)
            }
        } else {
            bakeBodies(for: additions)
            for (index, descriptor) in additions.enumerated() {
                acceptedPebbleIDs.insert(descriptor.id)
                let node = makePebbleNode(descriptor)
                let diameter = node.radius * 2
                let columns = max(1, Int(interiorRect.width / diameter))
                node.position = CGPoint(
                    x: min(interiorRect.maxX - node.radius,
                        interiorRect.minX + node.radius + CGFloat(index % columns) * diameter),
                    y: min(interiorRect.maxY - node.radius,
                        currentFloorY + node.radius + CGFloat(index / columns) * diameter)
                )
                node.zRotation = deterministicAngle(for: descriptor.id)
                node.markLanded()
                insertPebble(node)
            }
        }
        guard !removedIDs.isEmpty || !additions.isEmpty || previousTotal != screenTimeObstacleUnitCount else { return }
        // Stones placed at once or carried away change the jar's area now;
        // dropped ones rescale the pile when they land.
        reconcileJarScale()
        publishPhysicalContentChangeIfNeeded(force: true)
        resetIdleObservation()
        resumeSimulation()
    }

    /// A decimal carry has a small, black-only formation gesture. The old
    /// shapes are nonphysical copies; the resulting black root is immediately
    /// the sole physics body, so animation can never duplicate credited units.
    private func presentScreenTimeObstacleCarry(
        removedBodies: [PebbleNode],
        additions: [PebbleDescriptor]
    ) -> UUID? {
        guard !reduceMotion,
              removedBodies.count >= 2,
              let destination = additions.first(where: { candidate in
                  guard let target = candidate.screenTimeObstacle else { return false }
                  return !target.isHistoryPile && removedBodies.allSatisfy {
                      ($0.descriptor.screenTimeObstacle?.level ?? target.level) < target.level
                  }
              })
        else { return nil }
        let center = removedBodies.reduce(CGPoint.zero) {
            CGPoint(x: $0.x + $1.position.x, y: $0.y + $1.position.y)
        }
        let point = CGPoint(
            x: center.x / CGFloat(removedBodies.count),
            y: center.y / CGFloat(removedBodies.count)
        )
        let effect = SKNode()
        effect.name = "obstacle.fusion"
        worldNode.addChild(effect)
        for source in removedBodies {
            guard let obstacle = source.descriptor.screenTimeObstacle else { continue }
            let fragment = SKShapeNode()
            let count = ScreenTimeObstacleAppearance.apply(
                to: fragment,
                descriptor: obstacle,
                radius: source.localRadius,
                scale: artworkScale,
                textureJarScale: source.textureJarScale
            )
            count?.setScale(1 / max(source.jarScale, 0.01))
            fragment.setScale(source.xScale)
            fragment.position = source.position
            fragment.zRotation = source.zRotation
            // The view ignores sibling order: the fading fragments take the
            // top stacking slot, so they stay above the resting bodies as
            // the effect container (added last) used to.
            fragment.zPosition = JarZPosition.pebble(stackingIndex: JarZPosition.stackingSlots - 1)
            effect.addChild(fragment)
            fragment.run(.group([
                .move(to: point, duration: 0.28),
                .scale(to: 0.25 * source.xScale, duration: 0.28),
                .fadeOut(withDuration: 0.28)
            ]))
        }
        effect.run(.sequence([.wait(forDuration: 0.3), .removeFromParent()]))
        let node = makePebbleNode(destination)
        let range = allowedHorizontalRange(at: point.y, radius: node.radius)
        // F3 (review F7): the new root forms a little above the fragments,
        // away from the surface they rest on: along the gravity frame's up,
        // as its birth velocity (straight up for an upright phone, as
        // before), inside the same clamp.
        let up = gestureFrame.up
        node.position = CGPoint(
            x: min(max(point.x + up.dx * 12, range.lowerBound), range.upperBound),
            y: min(max(point.y + up.dy * 12, currentFloorY + node.radius + 6), interiorRect.maxY - node.radius)
        )
        node.setScale(0.4 * node.jarScale)
        node.alpha = 0.25
        node.physicsBody?.velocity = CGVector(dx: up.dx * 32, dy: up.dy * 32)
        node.run(.scale(to: node.jarScale, duration: 0.28), withKey: PebbleNode.birthActionKey)
        node.run(.fadeIn(withDuration: 0.28))
        acceptedPebbleIDs.insert(destination.id)
        insertPebble(node)
        return destination.id
    }
    /// Observation-only test seam: a tap must actively drive exactly one body.
    /// Other gems move only when SpriteKit resolves a real contact.
    var activeTapDrivenBodyCount: Int { pendingTapKick?.kicks.count ?? 0 }
    var activeTapMotionPebbleID: UUID? { activeTapMotion?.pebbleID }
    var isInteractionMotionActive: Bool { interactionMotionWindow != nil }
    var snapshotRect: CGRect { outerJarRect }

    /// The time core (or the colourless vessel) that Home draws behind this
    /// scene, set by the SwiftUI owner; share snapshots draw it behind the
    /// bottle so the exported jar shows the same centrepiece. Presentation
    /// only.
    var shareCore: JarShareCore?

    /// Whether any live body the capture shows overlaps `rect` (scene
    /// coordinates): a share animation must never draw the core over them.
    /// Bodies `hides` leaves out of the image (Screen Time stones, a
    /// self-reported gem left out of the share) do not count.
    func hasBody(intersecting rect: CGRect, hides: (PebbleDescriptor) -> Bool = { _ in false }) -> Bool {
        livePebbles.contains { pebble in
            guard !hides(pebble.descriptor) else { return false }
            let r = pebble.radius
            return CGRect(x: pebble.position.x - r, y: pebble.position.y - r, width: r * 2, height: r * 2)
                .intersects(rect)
        }
    }

    /// Up to `count` points where a glint may catch light in a share
    /// animation: the upper-left facet of the highest resting study gems
    /// the capture shows (never a Screen Time stone, and never a gem
    /// `hides` leaves out, whose place is a hole in the image), in scene
    /// coordinates.
    func shareGlintAnchors(count: Int = 4, hides: (PebbleDescriptor) -> Bool = { _ in false }) -> [CGPoint] {
        livePebbles
            .filter { !$0.descriptor.isScreenTimeObstacle && !hides($0.descriptor) && $0.hasLanded && $0.position.x.isFinite && $0.position.y.isFinite }
            .sorted { ($0.position.y + $0.radius, $0.descriptor.id.uuidString) > ($1.position.y + $1.radius, $1.descriptor.id.uuidString) }
            .prefix(max(0, count))
            .map { CGPoint(x: $0.position.x - $0.radius * 0.32, y: $0.position.y + $0.radius * 0.42) }
    }

    /// Share of the interior height left free between the highest body and
    /// the mouth (worst-case capacity reviews; presentation only).
    var pileHeadroomFraction: CGFloat {
        let interior = interiorRect
        let top = livePebbles.map { $0.position.y + $0.radius }.max() ?? interior.minY
        return max(0, (interior.maxY - top) / max(interior.height, 1))
    }

    // MARK: Jar-wide scale (D4)

    /// The scale every study body is shown at (`JarScalePolicy`; Screen Time
    /// stones use their own capped share of it). It changes only when a
    /// drop lands, a fusion completes, the jar restores, or its content is
    /// replaced (history sync, rotation, Screen Time); a smaller jar may
    /// shrink it at once, a larger one never grows it by itself.
    private(set) var jarScale: CGFloat = 1
    /// The scale the pile moves to once the incoming drop has landed.
    private var scheduledJarScale: CGFloat?
    /// A landing asked for the scheduled scale; applied on the next update,
    /// outside SpriteKit's contact callback.
    private var appliesScheduledJarScale = false
    /// Every scale change so far (Debug reviews and tests).
    private(set) var jarScaleChangeCount = 0
    /// The animated scale change whose rung is still baking off the main
    /// thread (its `jarScaleChangeCount`); nil once its textures are shown.
    private(set) var pendingScaleBakeChange: Int?
    /// That change's background bake, which the deadline takes over.
    private var pendingScaleBake: GemTextureAtlas.BackgroundBake?
    /// How many rung bakes missed `scaleBakeDeadline` and were finished in
    /// place for the visible bodies (Debug reviews and tests).
    private(set) var scaleBakeFallbackCount = 0
    /// A rung's background bake gets this long (round 13): the bodies show
    /// their former, slightly upscaled texture meanwhile, never longer than
    /// the 0.5 s transition itself.
    static let scaleBakeDeadline: TimeInterval = JarScalePolicy.transitionDuration
    /// Bands the settled pile stays below (the time core, the Home HUD),
    /// set by the SwiftUI owner (round 12). Empty keeps the area rule only.
    var pileClearances: [JarPileClearance] = [] {
        didSet {
            guard pileClearances != oldValue else { return }
            // A higher ceiling (the completion card closed, the core moved
            // up) lets the next landing or fusion grow the pile again.
            let rose = pileClearances.count != oldValue.count
                || zip(pileClearances, oldValue).contains { $0.ceiling > $1.ceiling + 8 }
            if rose { pileHeightCap = JarScalePolicy.maximumScale }
            // A resting jar under a lower ceiling (the card shortened it)
            // steps down now; an awake one does when it settles.
            if isIdlePaused { enforcePileClearances() }
        }
    }
    /// The largest scale the settled pile may take under `pileClearances`
    /// (learned when it settles; the area rule still applies below it).
    private(set) var pileHeightCap: CGFloat = JarScalePolicy.maximumScale
    /// True from the moment ten gems start to converge until their crystal
    /// has flashed (about 0.9 s): the core's labels step aside meanwhile.
    @Published private(set) var isFusionSpotlightActive = false
    /// The newest fusion's spotlight: an earlier fusion's timer clears the
    /// flag only while it is still the newest (round 14; back-to-back
    /// roll-ups after a restore, or a ×10 cascading into a ×100).
    private var fusionSpotlightToken: UInt64 = 0
    /// The scene has drawn at least one frame. Before that (a restore or
    /// the first layout of a new Home) scale changes apply at once, so a jar
    /// never visibly resizes while it appears.
    private var hasRenderedFrame = false

    private var interiorArea: CGFloat {
        interiorRect.width * interiorRect.height
    }

    /// Σπr² at the bodies' own radii: the live bodies and `extra` (the
    /// incoming drop or a new crystal). Queued drops count only once they
    /// spawn, so a waiting reward never resizes the pile before it lands.
    private func jarBaseArea(adding extra: [PebbleDescriptor] = []) -> CGFloat {
        JarScalePolicy.baseArea(
            radii: livePebbles.map(\.localRadius) + extra.map(\.radius)
        )
    }

    /// The scale the jar resolves to for its current content (plus `extra`),
    /// with the policy's hysteresis against the scale it shows now.
    private func resolvedJarScale(adding extra: [PebbleDescriptor] = []) -> CGFloat {
        min(
            JarScalePolicy.resolvedScale(
                current: jarScale,
                baseArea: jarBaseArea(adding: extra),
                interiorArea: interiorArea
            ),
            pileHeightCap
        )
    }

    /// Resting gems stack about this much of a restore row's height.
    static let restoreRowNesting: CGFloat = 0.75

    /// Highest resting body over `minX...maxX` (scene coordinates), from
    /// the bodies themselves (landed, not leaving for a fusion).
    private func restingPileTop(minX: CGFloat, maxX: CGFloat) -> CGFloat {
        livePebbles.reduce(CGFloat.zero) { top, pebble in
            guard !pebble.isRemovedForBake, pebble.hasLanded,
                  pebble.position.x.isFinite, pebble.position.y.isFinite
            else { return top }
            let radius = pebble.radius
            guard pebble.position.x + radius >= minX, pebble.position.x - radius <= maxX else { return top }
            return max(top, pebble.position.y + radius)
        }
    }

    /// Round 12 (D4): the area rule sizes the gems, and the settled pile
    /// keeps below the core and the HUD. When the pile rests over one of
    /// `pileClearances`, the whole jar steps down (0.5 s) to the rung whose
    /// pile fits, never below that band's floor, and remembers it as a cap
    /// for later landings; a pile with room for two more rungs lifts the cap
    /// again (it grows at the next landing or fusion, never by itself).
    ///
    /// `fromRestoreRows`: the pile is the restore's rows, not yet settled.
    /// Rows stack a whole diameter each where resting gems nest, so their
    /// height is taken at `restoreRowNesting`, and optional bands wait for
    /// the settled pile (an over-tall estimate never costs the gems size).
    @discardableResult
    private func enforcePileClearances(fromRestoreRows: Bool = false) -> Bool {
        guard !pileClearances.isEmpty, !isBakeInProgress, !livePebbles.isEmpty else { return false }
        // F3: the bands measure an upright pile's height over the floor per
        // screen column. A pile that settled more than 15° off the jar's
        // own down (held tilted, sideways or upside down) heaps against the
        // lower wall or lies at the cap, so it neither steps the scale down
        // nor lifts the cap: the phone's pose never changes the scale. It is
        // judged again when it settles upright. Restore rows are judged by
        // the gravity they will settle under (`restore` sets it first).
        guard JarGravityMapping.standsUpright(pileGravityVector) else { return false }
        let floor = currentFloorY
        var stepped: CGFloat?
        for clearance in pileClearances where !(fromRestoreRows && clearance.isOptional) {
            var top = restingPileTop(minX: clearance.minX, maxX: clearance.maxX)
            if fromRestoreRows, top > floor {
                top = floor + (top - floor) * Self.restoreRowNesting
            }
            if let scale = clearance.steppedScale(current: jarScale, top: top, floor: floor) {
                stepped = min(stepped ?? scale, scale)
            }
        }
        if let stepped, stepped < jarScale - 0.0001 {
            pileHeightCap = stepped
            applyJarScale(stepped, animated: true)
            return true
        }
        guard pileHeightCap < JarScalePolicy.maximumScale - 0.0001 else { return false }
        let grown = min(
            JarScalePolicy.maximumScale,
            jarScale * pow(JarScalePolicy.rungRatio, CGFloat(JarScalePolicy.growthRungs))
        )
        let roomy = pileClearances.allSatisfy { clearance in
            clearance.fits(
                top: restingPileTop(minX: clearance.minX, maxX: clearance.maxX),
                floor: floor,
                current: jarScale,
                grown: grown
            )
        }
        if roomy { pileHeightCap = max(pileHeightCap, grown) }
        return false
    }

    /// Every body of the scene is created here, at its share of the jar
    /// scale (`studyScale`, the current scale by default).
    private func makePebbleNode(_ descriptor: PebbleDescriptor, studyScale: CGFloat? = nil) -> PebbleNode {
        let node = PebbleNode(
            descriptor: descriptor,
            reduceMotion: reduceMotion,
            rareRewardMode: rareRewardMode,
            artworkScale: artworkScale,
            jarScale: JarScalePolicy.bodyScale(for: descriptor, studyScale: studyScale ?? jarScale),
            effectsIntensity: effectsIntensity,
            showsMonthEngraving: showsMonthLabels
        )
        node.lightEdgeFade = lightEdgeFade
        return node
    }

    /// Points the edge fade at this view's drawable (round 13). Cheap when
    /// nothing changed, so it also runs on every awake frame: a view that
    /// joins its window or changes size is corrected on its next frame.
    /// Before the view has a window, its drawable follows the display
    /// scale the SwiftUI owner set (`artworkScale`).
    private func refreshLightEdgeFade() {
        guard let view, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let pixelScale = view.window != nil ? view.contentScaleFactor : artworkScale
        lightEdgeFade.update(stageSize: size, pixelScale: pixelScale)
    }

    /// Moves every live body to `newScale`. Animated changes last
    /// `JarScalePolicy.transitionDuration` and move the visual and the
    /// physics radius together, a few percent a frame, so the solver
    /// separates growing neighbours gently; the pile is woken for them and
    /// a wall rescue runs when they end. The misses of the new size bake in
    /// one parallel pass: off the main thread for an animated change (the
    /// bodies keep their textures until it is in, round 12), at once for an
    /// instant one (a restore, a jar not yet drawn).
    private func applyJarScale(_ rawScale: CGFloat, animated: Bool) {
        scheduledJarScale = nil
        appliesScheduledJarScale = false
        let newScale = PebbleNode.sanitizedJarScale(rawScale)
        let bodies = livePebbles
        let needsChange = abs(newScale - jarScale) > 0.0001
            || bodies.contains {
                abs($0.jarScaleTarget - JarScalePolicy.bodyScale(for: $0.descriptor, studyScale: newScale)) > 0.0001
            }
        guard needsChange else { return }
        jarScale = newScale
        jarScaleChangeCount += 1
        let duration = animated && view != nil && hasRenderedFrame ? JarScalePolicy.transitionDuration : 0
        let bakesAhead = duration > 0 && Self.bakesScaleTransitionsInBackground
        if bakesAhead {
            let change = jarScaleChangeCount
            pendingScaleBakeChange = change
            pendingScaleBake = nil
            let run = GemTextureAtlas.shared.bakeInBackground(bakeRequests(for: bodies.map(\.descriptor))) { [weak self] in
                self?.adoptScaleBake(of: change)
            }
            if pendingScaleBakeChange == change { pendingScaleBake = run }
            // Round 13: a bake still out after `scaleBakeDeadline` (a busy
            // device, a large pile) is finished in place for the bodies on
            // screen, so a stale texture never outlives the transition.
            if pendingScaleBakeChange == change {
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.scaleBakeDeadline) { [weak self] in
                    MainActor.assumeIsolated {
                        self?.finishScaleBakeAtDeadline(of: change)
                    }
                }
            }
        } else {
            pendingScaleBakeChange = nil
            pendingScaleBake = nil
            bakeBodies(for: bodies.map(\.descriptor))
        }
        for pebble in bodies {
            pebble.transitionJarScale(
                to: JarScalePolicy.bodyScale(for: pebble.descriptor, studyScale: newScale),
                duration: duration,
                refreshesTexture: !bakesAhead
            )
            pebble.physicsBody?.isResting = false
        }
        removeAction(forKey: "jar.scale.rescue")
        if duration > 0 {
            run(.sequence([
                .wait(forDuration: duration + 0.05),
                .run { [weak self] in self?.rescuePebblesInsideWalls() }
            ]), withKey: "jar.scale.rescue")
        } else {
            rescuePebblesInsideWalls()
        }
        resumeSimulation()
#if DEBUG && targetEnvironment(simulator)
        JarFrameProbe.shared?.note(String(
            format: "jarScale=%.3f bodies=%d A0=%.0f interior=%.0f",
            newScale,
            bodies.count,
            jarBaseArea(),
            interiorArea
        ))
#endif
    }

    /// The background bake of `change` is in: every body shows the texture
    /// of the scale it is moving to. A newer change hands its own over.
    private func adoptScaleBake(of change: Int) {
        guard jarScaleChangeCount == change else { return }
        if pendingScaleBakeChange == change {
            pendingScaleBakeChange = nil
            pendingScaleBake = nil
        }
        livePebbles.forEach { $0.adoptJarScaleTexture() }
        if isIdlePaused { requestRedraw() }
    }

    /// `scaleBakeDeadline` passed and the background bake of `change` is
    /// still out: finish what the visible bodies need here and show it.
    /// Round 14: the images the background bake has not started are baked
    /// here in one parallel pass and the ones it is baking are waited for,
    /// so none is baked twice (the two passes no longer compete for every
    /// core at the end of the transition). Bodies that are hidden or
    /// leaving for a fusion wait for the background bake. Tests call it
    /// directly to stand in for a slow bake.
    func finishScaleBakeAtDeadline(of change: Int) {
        guard jarScaleChangeCount == change, pendingScaleBakeChange == change else { return }
        pendingScaleBakeChange = nil
        scaleBakeFallbackCount += 1
        let visible = livePebbles.filter { !$0.isHidden && !$0.isRemovedForBake && $0.alpha > 0 }
        let requests = bakeRequests(for: visible.map(\.descriptor))
        if let run = pendingScaleBake {
            pendingScaleBake = nil
            GemTextureAtlas.shared.finishInBackgroundBake(run, names: Set(requests.map(\.name)))
        }
        // Anything the background bake never had (none, normally).
        GemTextureAtlas.shared.bakeMissing(requests)
        visible.forEach { $0.adoptJarScaleTexture() }
        if isIdlePaused { requestRedraw() }
#if DEBUG && targetEnvironment(simulator)
        JarFrameProbe.shared?.note("scaleBake=deadline bodies=\(visible.count)")
#endif
    }

    /// Re-resolves the scale for the current content (after a history
    /// sync, a rotation to the shelf or a Screen Time change). Never during
    /// a fusion: its sources have left the pile but its crystal has not
    /// arrived yet, and the fusion resolves the scale itself.
    private func reconcileJarScale(animated: Bool = true) {
        guard !isBakeInProgress else { return }
        applyJarScale(resolvedJarScale(), animated: animated)
    }

    init(
        size: CGSize = CGSize(
            width: Constants.Jar.defaultSceneWidth,
            height: Constants.Jar.height
        ),
        soundSynth: SoundSynth? = nil,
        haptics: Haptics? = nil
    ) {
#if DEBUG && targetEnvironment(simulator)
        JarFrameProbe.shared?.markHomeStart()
        let initStart = CACurrentMediaTime()
        defer {
            JarFrameProbe.shared?.note(String(format: "scene-init ms=%.1f", (CACurrentMediaTime() - initStart) * 1_000))
        }
#endif
        self.soundSynth = soundSynth ?? .shared
        self.haptics = haptics ?? .shared
        super.init(size: size)
        scaleMode = .resizeFill
        backgroundColor = .clear
        physicsWorld.gravity = Constants.Jar.gravityVector
        appliedGravityVector = Constants.Jar.gravityVector
        physicsWorld.contactDelegate = self
        installSceneGraph()
        observeAccessibilitySettings()
    }

    required init?(coder aDecoder: NSCoder) {
        soundSynth = .shared
        haptics = .shared
        super.init(coder: aDecoder)
        scaleMode = .resizeFill
        backgroundColor = .clear
        physicsWorld.gravity = Constants.Jar.gravityVector
        appliedGravityVector = Constants.Jar.gravityVector
        physicsWorld.contactDelegate = self
        installSceneGraph()
        observeAccessibilitySettings()
    }

    deinit {
        if let reduceMotionObserver {
            NotificationCenter.default.removeObserver(reduceMotionObserver)
        }
        if let reduceTransparencyObserver {
            NotificationCenter.default.removeObserver(reduceTransparencyObserver)
        }
        if let differentiateWithoutColorObserver {
            NotificationCenter.default.removeObserver(differentiateWithoutColorObserver)
        }
        if let increasedContrastObserver {
            NotificationCenter.default.removeObserver(increasedContrastObserver)
        }
    }

    override func didMove(to view: SKView) {
        // One source of truth for the bake scale: the SwiftUI owner sets
        // `displayScale` before its first restore; the window's screen is
        // only a fallback once the view is really on one.
        if let screenScale = view.window?.screen.scale {
            artworkScale = screenScale
        }
        view.preferredFramesPerSecond = Constants.Jar.targetFramesPerSecond
        view.ignoresSiblingOrder = true
        view.allowsTransparency = true
        soundSynth.prepare()
        haptics.prepare()
        rebuildGeometry()
        refreshLightEdgeFade()
        // A new SKView (Home shown again) presents a resting jar: draw its
        // frame once, then let the render loop stop again (jar-01).
        requestRedraw()
    }

    override func didChangeSize(_ oldSize: CGSize) {
        super.didChangeSize(oldSize)
        rebuildGeometry()
        refreshLightEdgeFade()
        // A smaller jar may shrink the pile at once (its budget is part of
        // the interior); a larger one waits for the next landing or fusion.
        if !isBakeInProgress, !livePebbles.isEmpty {
            let resolved = resolvedJarScale()
            if resolved < jarScale - 0.0001 {
                applyJarScale(resolved, animated: true)
            }
        }
    }

    func configureBase(
        strata: [JarStratumVisual],
        bedrock: JarBedrockVisual?,
        showsMonthLabels: Bool
    ) {
        let previouslyPersistedIDs = persistedBakedPebbleIDs
        visualStrata = JarStratumVisual.normalized(strata)
        persistedBakedPebbleIDs = Set(visualStrata.flatMap(\.sessionIDs))
        persistedStratumIDs = Set(visualStrata.map(\.id))
        acceptedPebbleIDs.subtract(previouslyPersistedIDs)
        acceptedPebbleIDs.formUnion(persistedBakedPebbleIDs)
        dropQueue.removeAll {
            persistedBakedPebbleIDs.contains($0.descriptor.id)
        }
        mutedLandingIDs.subtract(persistedBakedPebbleIDs)
        for pebble in livePebbles
        where persistedBakedPebbleIDs.contains(pebble.descriptor.id) {
            pebble.removeFromParent()
        }
        // Bedrock is intentionally ignored. The legacy row stays in SwiftData,
        // but fixed layers no longer exist in the live jar.
        self.bedrock = nil
        historyDescriptors = visualStrata.map(\.aggregateDescriptor)
        self.showsMonthLabels = showsMonthLabels
        renderBaseLayers()
        rebuildFloor()
        rescuePebblesBelowFloor()
        synchronizeHistoryBodies()
        resumeSimulation()
    }

    /// Installs active root aggregates. Legacy strata may be supplied during
    /// migration; an AggregatePebble with the same id always wins.
    func configureAggregates(
        _ aggregates: [AggregatePebble],
        legacyStrata: [JarStratumVisual] = []
    ) {
        guard timeFusionSnapshot == nil else { return }
        let previouslyPersistedIDs = persistedBakedPebbleIDs
        let previousHistory = historyDescriptors
        let previousQueuedDrops = dropQueue.count
        let roots = AggregatePebblePolicy.visibleRoots(from: aggregates)
        let aggregateDescriptors = roots.map(PebbleDescriptor.init(aggregate:))
        // A migrated legacy stratum can now be a non-root leaf in the compact
        // hierarchy. Suppress it whenever any modern row with the same ID
        // exists, not only when that modern row is one of the visible roots.
        let modernAggregateIDs = Set(aggregates.map(\.id))
        let legacyDescriptors = JarStratumVisual.normalized(legacyStrata)
            .filter { !modernAggregateIDs.contains($0.id) }
            .map(\.aggregateDescriptor)
        visualStrata = legacyStrata
        bedrock = nil
        historyDescriptors = (aggregateDescriptors + legacyDescriptors).sorted {
            if $0.createdAt == $1.createdAt { return $0.id.uuidString < $1.id.uuidString }
            return $0.createdAt < $1.createdAt
        }
        // Root descriptors intentionally have no flattened membership above
        // level one. Direct leaf rows (plus legacy strata) are sufficient to
        // suppress already-grouped live pebbles without expanding the tree.
        persistedBakedPebbleIDs = AggregatePebblePolicy.directSessionIDs(from: aggregates)
            .union(legacyStrata.flatMap(\.sessionIDs))
        persistedStratumIDs = Set(historyDescriptors.map(\.id))
        suspendedAggregateIDs.subtract(persistedStratumIDs)
        acceptedPebbleIDs.subtract(previouslyPersistedIDs)
        acceptedPebbleIDs.formUnion(persistedBakedPebbleIDs)
        dropQueue.removeAll { persistedBakedPebbleIDs.contains($0.descriptor.id) }
        mutedLandingIDs.subtract(persistedBakedPebbleIDs)
        var removedLiveBody = false
        for pebble in livePebbles
        where persistedBakedPebbleIDs.contains(pebble.descriptor.id) {
            pebble.removeFromParent()
            removedLiveBody = true
        }
        let historyBodiesChanged = synchronizeHistoryBodies()
        rebuildFloor()
        // launch-perf (b): Home re-applies its roots whenever a menu or a
        // sheet opens or closes. The same roots, grams and presentation must
        // not wake a resting jar (each wake kept it awake ~3 s: ~0.4 s of
        // main thread and ~180 GPU frames on an iPhone 12 mini).
        let changed = historyBodiesChanged
            || removedLiveBody
            || dropQueue.count != previousQueuedDrops
            || persistedBakedPebbleIDs != previouslyPersistedIDs
            || !PebbleDescriptor.haveSamePresentation(previousHistory, historyDescriptors)
        if changed { resumeSimulation() }
    }

    /// Restores bodies without replaying the reward animation. They are shelf-packed and
    /// allowed to settle naturally, avoiding a noisy waterfall at every app launch.
    func restore(pebbles descriptors: [PebbleDescriptor]) {
        interactionMotionWindow = nil
        finishActiveTapMotion(forceReturn: false)
        transientMotionGate.invalidate()
        tapPresentationStartPositions.removeAll()
        tapPresentationPrimaryID = nil
        tapPresentationMaximumRise = 0
        tapPresentationMaximumDisplacement = 0
        tapPresentationMovedSecondaryCount = 0
        aboveEntryPebbleIDs.removeAll()
        enteringPhases.removeAll()
        movingPileLightIDs.removeAll()
        pileLightRestObservations.removeAll()
        refreshLidPresentation(animated: false)
        slowNewGemSince.removeAll()
        completionDropTracking = nil
        trialDrop = nil
        cancelActiveBakeForRestore()
        dropQueue.removeAll()
        mutedLandingIDs.removeAll()
        acceptedPebbleIDs.removeAll()
        acceptedPebbleIDs.formUnion(persistedBakedPebbleIDs)
        interactionCollisionBudget.cancel()
        worldNode.children
            .compactMap { $0 as? PebbleNode }
            .forEach { $0.removeFromParent() }
        worldNode.children.first { $0.name == "obstacle.fusion" }?.removeFromParent()

        var cursorX = interiorRect.minX
        var cursorY = currentFloorY
        var rowHeight = CGFloat.zero

        let combinedDescriptors = historyDescriptors + descriptors.filter {
            !persistedBakedPebbleIDs.contains($0.id) && !$0.isScreenTimeObstacle
                && (timeFusionSnapshot == nil || $0.isAchievement || $0.isTutorial)
        } + ScreenTimeObstacleProjection.visibleDescriptors(
            totalUnits: screenTimeObstacleUnitCount
        ).map(PebbleDescriptor.init(screenTimeObstacle:))
        let uniqueDescriptors = combinedDescriptors.filter {
            acceptedPebbleIDs.insert($0.id).inserted
        }
        let studyDescriptors = uniqueDescriptors.filter { !$0.isScreenTimeObstacle }
        let initiallyVisible = Array(studyDescriptors.prefix(Constants.Jar.maxPhysicsBodies))
            + uniqueDescriptors.filter(\.isScreenTimeObstacle)
        // D4: the restored content (overflow drops included) sets the scale
        // before any body exists, so nothing rescales after the layout.
        scheduledJarScale = nil
        appliesScheduledJarScale = false
        // The new bodies bake in place below: no rung bake is pending.
        pendingScaleBakeChange = nil
        pendingScaleBake = nil
        let restoredScale = min(
            JarScalePolicy.resolvedScale(
                current: jarScale,
                baseArea: JarScalePolicy.baseArea(radii: uniqueDescriptors.map(\.radius)),
                interiorArea: interiorArea
            ),
            pileHeightCap
        )
        if abs(restoredScale - jarScale) > 0.0001 {
            jarScale = restoredScale
            jarScaleChangeCount += 1
        }
#if DEBUG && targetEnvironment(simulator)
        let restoreStart = CACurrentMediaTime()
        let bakedBefore = GemTextureAtlas.shared.statistics.keptImages
#endif
        bakeBodies(for: initiallyVisible)
        // Rows are centred: with the large gems of a young jar (D4), a
        // first gem rests under the core instead of in a corner.
        var row: [PebbleNode] = []
        func centerRow() {
            let slack = max(0, interiorRect.maxX - cursorX) / 2
            row.forEach { $0.position.x += slack }
            row.removeAll()
        }
        for descriptor in initiallyVisible {
            let node = makePebbleNode(descriptor)
            if cursorX + node.radius * 2 > interiorRect.maxX {
                centerRow()
                cursorX = interiorRect.minX
                cursorY += rowHeight * 2
                rowHeight = .zero
            }
            rowHeight = max(rowHeight, node.radius)
            node.position = CGPoint(
                x: cursorX + node.radius,
                y: min(cursorY + node.radius, interiorRect.maxY - node.radius)
            )
            // jar-05: the same gem keeps the same angle on every restore, so
            // the planning preview does not reshuffle when it is rebuilt.
            node.zRotation = deterministicAngle(for: descriptor.id)
            node.markLanded()
            insertPebble(node)
            row.append(node)
            cursorX += node.radius * 2
        }
        centerRow()
#if DEBUG && targetEnvironment(simulator)
        JarFrameProbe.shared?.note(String(
            format: "restore bodies=%d baked=%d ms=%.1f",
            initiallyVisible.count,
            GemTextureAtlas.shared.statistics.keptImages - bakedBefore,
            (CACurrentMediaTime() - restoreStart) * 1_000
        ))
#endif
        let overflow = studyDescriptors.dropFirst(Constants.Jar.maxPhysicsBodies)
        let now = interactionClock()
        for descriptor in overflow {
            mutedLandingIDs.insert(descriptor.id)
            dropQueue.append(
                QueuedDrop(
                    descriptor: descriptor,
                    horizontalUnit: interiorDropHorizontalUnit(),
                    origin: .interior,
                    readyUptime: now,
                    needsSpecialAnticipation: false
                )
            )
        }
        publishPhysicalContentChangeIfNeeded()
        resetIdleObservation()
        // F3: the rows replace the pile and settle under the live gravity,
        // not under the pose the removed pile rested in (a sheet may have
        // reset the gravity since, or the phone turned while Home was
        // covered). The clearances below and the next wake judge by it.
        settledReading = poseReading ?? appliedReading ?? .flat
        settledGravityVector = appliedGravityVector
        refollow = JarGravityMapping.Refollow(wakePose: settledReading)
        // The rows start on the floor: they leave it only for a live
        // gravity off it.
        awakePileLeftTheFloor = !JarGravityMapping.restsOnTheFloor(appliedGravityVector)
        // The rows just laid out already tell roughly whether the pile
        // clears the core and the HUD: step down now, before the jar is
        // first drawn (the settled pile corrects it when it rests).
        enforcePileClearances(fromRestoreRows: true)
        refreshPileLight(animated: false)
        resumeSimulation()
    }

    /// Stops automatic retries for a transaction that failed outside SpriteKit.
    /// Its source records can be restored immediately without causing another
    /// formation/save loop on the following update frame.
    func suspendAggregateAfterPersistenceFailure(id: UUID) {
        suspendedAggregateIDs.insert(id)
        hasReportedHardLimit = false
        resetIdleObservation()
    }

    /// Re-enables exactly one user-requested attempt. A second failure suspends
    /// the same deterministic id again, so repeated storage errors never turn
    /// into an automatic animation/save loop.
    @discardableResult
    func retryAggregatePersistence(id: UUID) -> Bool {
        guard suspendedAggregateIDs.remove(id) != nil,
              !isBakeInProgress
        else { return false }
        resumeSimulation()
        let didBegin = beginBakeIfNeeded(force: true)
        if !didBegin {
            // A missing callback or temporarily unsettled source must not turn
            // a failed button press back into automatic retry mode.
            suspendedAggregateIDs.insert(id)
        }
        return didBegin
    }

    /// Returns whether any body was removed, replaced or added.
    @discardableResult
    private func synchronizeHistoryBodies() -> Bool {
        let wanted = Dictionary(uniqueKeysWithValues: historyDescriptors.map { ($0.id, $0) })
        let wantedIDs = Set(wanted.keys)
        let removedIDs = installedHistoryIDs.subtracting(wantedIDs)
        if !removedIDs.isEmpty {
            dropQueue.removeAll { removedIDs.contains($0.descriptor.id) }
            acceptedPebbleIDs.subtract(removedIDs)
            livePebbles
                .filter { removedIDs.contains($0.descriptor.id) }
                .forEach { $0.removeFromParent() }
        }

        // A synchronized row may be repaired in place while retaining its
        // stable UUID. Identity alone therefore cannot prove that the SpriteKit
        // snapshot still has the right color, count, mass or radius.
        let replacements: [(PebbleNode, PebbleDescriptor)] = livePebbles.compactMap {
            pebble in
            guard let descriptor = wanted[pebble.descriptor.id],
                  !pebble.descriptor.hasSamePresentation(as: descriptor)
            else { return nil }
            return (pebble, descriptor)
        }
        if !replacements.isEmpty {
            finishActiveTapMotion(forceReturn: false)
            transientMotionGate.invalidate()
            for (pebble, descriptor) in replacements {
                replaceHistoryBody(pebble, with: descriptor)
            }
        }

        for index in dropQueue.indices {
            let queued = dropQueue[index]
            guard let descriptor = wanted[queued.descriptor.id],
                  !queued.descriptor.hasSamePresentation(as: descriptor)
            else { continue }
            dropQueue[index] = QueuedDrop(
                descriptor: descriptor,
                horizontalUnit: queued.horizontalUnit,
                origin: queued.origin,
                readyUptime: queued.readyUptime,
                needsSpecialAnticipation: queued.needsSpecialAnticipation
            )
        }

        let existingIDs = Set(livePebbles.map { $0.descriptor.id })
            .union(dropQueue.map { $0.descriptor.id })
        let additions = historyDescriptors.filter { !existingIDs.contains($0.id) }
        bakeBodies(for: additions)
        for (index, descriptor) in additions.enumerated() {
            guard acceptedPebbleIDs.insert(descriptor.id).inserted else { continue }
            let node = makePebbleNode(descriptor)
            let columns = max(1, Int(interiorRect.width / max(node.radius * 2, 1)))
            let column = index % columns
            let row = index / columns
            node.position = CGPoint(
                x: min(
                    interiorRect.maxX - node.radius,
                    interiorRect.minX + node.radius + CGFloat(column) * node.radius * 2
                ),
                y: min(
                    interiorRect.maxY - node.radius,
                    currentFloorY + node.radius + CGFloat(row) * node.radius * 2
                )
            )
            node.zRotation = deterministicAngle(for: descriptor.id)
            node.markLanded()
            insertPebble(node)
        }
        installedHistoryIDs = wantedIDs
        let changed = !removedIDs.isEmpty || !replacements.isEmpty || !additions.isEmpty
        if changed {
            reconcileJarScale()
        }
        publishPhysicalContentChangeIfNeeded(force: !replacements.isEmpty)
        // An unchanged pile keeps its idle countdown (launch-perf (b)).
        if changed { resetIdleObservation() }
        return changed
    }

    private func replaceHistoryBody(
        _ oldNode: PebbleNode,
        with descriptor: PebbleDescriptor
    ) {
        let oldBody = oldNode.physicsBody
        let oldPosition = oldNode.position
        let oldRotation = oldNode.zRotation
        let wasLanded = oldNode.hasLanded

        let node = makePebbleNode(descriptor)
        let minimumY = currentFloorY + node.radius
        let maximumY = interiorRect.maxY - node.radius
        let safeY = minimumY <= maximumY
            ? min(max(oldPosition.y, minimumY), maximumY)
            : interiorRect.midY
        let horizontalRange = allowedHorizontalRange(
            at: safeY,
            radius: node.radius
        )
        node.position = CGPoint(
            x: min(
                max(oldPosition.x, horizontalRange.lowerBound),
                horizontalRange.upperBound
            ),
            y: safeY
        )
        node.zRotation = oldRotation
        if wasLanded {
            node.markLanded()
        }

        oldNode.removeFromParent()
        insertPebble(node)
        if let oldBody, let body = node.physicsBody {
            body.velocity = oldBody.velocity
            body.angularVelocity = oldBody.angularVelocity
            body.linearDamping = oldBody.linearDamping
            body.angularDamping = oldBody.angularDamping
            body.usesPreciseCollisionDetection = oldBody.usesPreciseCollisionDetection
            body.isDynamic = oldBody.isDynamic
            body.isResting = oldBody.isResting
        }
        node.rememberObservedPosition()
        node.updatePresentationLighting(horizontal: opticalTiltFraction)
    }

    /// Adds a body on top of the bodies already in the jar. The view ignores
    /// sibling order (so SpriteKit can batch), which leaves ties at equal z
    /// unordered; each body therefore gets its own tiny stacking offset in
    /// insertion order — the order the node tree used to give — kept inside
    /// every layer's band (`JarZPosition.stackingSpan`).
    private func insertPebble(_ node: PebbleNode) {
        // A restore or a history repair can recreate a lit gem with the
        // same UUID. Its replacement has no spotlight children yet.
        earlyEffortSpotlightIDs.remove(node.descriptor.id)
        if nextStackingIndex >= JarZPosition.stackingSlots {
            // Renumber the live bodies compactly, keeping their order.
            let ordered = allPebbleNodes.sorted { $0.zPosition < $1.zPosition }
            for (index, pebble) in ordered.enumerated() {
                pebble.zPosition = JarZPosition.pebble(stackingIndex: index)
            }
            nextStackingIndex = ordered.count
        }
        node.zPosition = JarZPosition.pebble(stackingIndex: nextStackingIndex)
        nextStackingIndex += 1
        // Only a gem in its entry ritual feels the entry gravity field.
        node.physicsBody?.fieldBitMask = 0
        worldNode.addChild(node)
    }

    /// Bakes the bodies about to be created in one parallel pass (misses
    /// only), so a restore never bakes a full jar one body at a time on the
    /// main thread (§7.13).
    private func bakeBodies(for descriptors: [PebbleDescriptor]) {
#if DEBUG && targetEnvironment(simulator)
        guard !JarFrameProbe.disablesPrebake else { return }
#endif
        GemTextureAtlas.shared.bakeMissing(bakeRequests(for: descriptors))
    }

    /// The body bakes `descriptors` need at the current jar scale.
    private func bakeRequests(for descriptors: [PebbleDescriptor]) -> [GemTextureAtlas.BakeRequest] {
        let scale = artworkScale
        let studyScale = jarScale
        return descriptors.compactMap {
            PebbleNode.bakeRequest(
                for: $0,
                scale: scale,
                jarScale: JarScalePolicy.bodyScale(for: $0, studyScale: studyScale)
            )
        }
    }

    /// Whether an animated scale change bakes its new rung off the main
    /// thread (the Debug frame probe can measure the former synchronous
    /// bake by turning the pre-bake off).
    private static var bakesScaleTransitionsInBackground: Bool {
#if DEBUG && targetEnvironment(simulator)
        !JarFrameProbe.disablesPrebake
#else
        true
#endif
    }

    private func deterministicAngle(for id: UUID) -> CGFloat {
        let value = id.uuidString.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        return (CGFloat(abs(value % 10_000)) / 10_000 * 2 - 1) * .pi
    }

    /// Immediately queues a manual/restored reward drop. Multiple calls retain 180 ms spacing.
    func drop(_ descriptor: PebbleDescriptor) {
        enqueue(descriptor, delay: .zero)
    }

    func drop(_ descriptors: [PebbleDescriptor]) {
        for descriptor in descriptors {
            enqueue(descriptor, delay: .zero)
        }
    }

    /// Home releases this presentation after the completion card has closed
    /// and the jar is visible. Its lower half enters at the scene's top edge,
    /// then falls through the center of the neck without resizing the bottle.
    func dropFromAbove(_ descriptor: PebbleDescriptor) {
        enqueue(descriptor, delay: .zero, origin: .sceneTop)
    }

    /// Onboarding's trial gem (walk-std-12): it enters through the neck
    /// like Home's completion drop, then glides down a slow arc (about
    /// `fallDuration`, eased like a fall, with a little sideways drift and a
    /// turn) so a new person sees it arrive. Just above the floor physics
    /// takes it back, and the ordinary contact gives the landing thud, haptic,
    /// light and `onLanding`. The arc is timed in the scene's own clock, so
    /// it takes the same time whatever the frame rate. Recorded gems never
    /// use this.
    func dropTrialGem(_ descriptor: PebbleDescriptor, fallDuration: TimeInterval) {
        trialDrop = (descriptor.id, max(0.2, fallDuration))
        guard enqueue(descriptor, delay: .zero, origin: .sceneTop) else {
            trialDrop = nil
            return
        }
    }

    private func startTrialArc(for node: PebbleNode) {
        guard let trial = trialDrop, trial.id == node.descriptor.id,
              let body = node.physicsBody
        else { return }
        trialDrop = nil
        let start = node.position
        let end = CGPoint(
            x: start.x + interiorRect.width * 0.07,
            y: currentFloorY + node.radius + 1.5
        )
        let startRotation = node.zRotation
        let duration = trial.duration
        body.isDynamic = false
        let glide = SKAction.customAction(withDuration: duration) { node, elapsed in
            MainActor.assumeIsolated {
                let t = min(1, max(0, CGFloat(elapsed) / CGFloat(duration)))
                node.position = CGPoint(
                    x: start.x + (end.x - start.x) * sin(t * .pi / 2),
                    y: start.y + (end.y - start.y) * t * t
                )
                node.zRotation = startRotation - 0.55 * t
            }
        }
        node.run(.sequence([
            glide,
            .run { [weak node] in
                MainActor.assumeIsolated {
                    guard let body = node?.physicsBody else { return }
                    // A fall's speed in the scene's own units: the
                    // landing thud and haptic are the ordinary ones.
                    body.isDynamic = true
                    body.velocity = CGVector(dx: 0, dy: Constants.Jar.dropVerticalSpeed * 2.5)
                }
            }
        ]), withKey: Self.trialArcActionKey)
    }

    private static let trialArcActionKey = "trial.arc"

    /// Reduce Motion's trial gem: it appears at rest with a short fade
    /// instead of falling, and the landing still sounds and taps.
    func placeTrialGem(
        _ descriptor: PebbleDescriptor,
        fadeDuration: TimeInterval,
        completion: @escaping @MainActor () -> Void
    ) {
        restore(pebbles: [descriptor])
        guard let node = livePebbles.first(where: { $0.descriptor.id == descriptor.id }) else {
            completion()
            return
        }
        node.alpha = 0
        node.run(.sequence([
            .fadeIn(withDuration: max(0, fadeDuration)),
            .run { [weak self] in
                MainActor.assumeIsolated {
                    self?.soundSynth.playThud(impactSpeed: Constants.Jar.minimumLandingSpeed)
                    self?.haptics.playLanding(impactSpeed: Constants.Jar.minimumLandingSpeed)
                    completion()
                }
            }
        ]))
        resumeSimulation()
    }

    /// Removes items that rotate from the live jar into the permanent record
    /// shelf. Their persistence is untouched, and clearing the accepted IDs
    /// allows an older stone to reappear if a newer synced record is removed.
    func removePebbles(withIDs ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        dropQueue.removeAll { ids.contains($0.descriptor.id) }
        mutedLandingIDs.subtract(ids)
        acceptedPebbleIDs.subtract(ids)
        aboveEntryPebbleIDs.subtract(ids)
        forgetEntryState(for: ids)
        if let tracking = completionDropTracking, ids.contains(tracking.pebbleID) {
            completionDropTracking = nil
        }
        for pebble in livePebbles where ids.contains(pebble.descriptor.id) {
            pebble.removeFromParent()
        }
        reconcileJarScale()
        publishPhysicalContentChangeIfNeeded()
        resetIdleObservation()
        resumeSimulation()
    }

    /// Ends transient interaction work when the jar surface is no longer active.
    /// Delayed tap callbacks cannot resume an old interaction on return.
    func cancelInteractionPresentation() {
        finishActiveTapMotion(forceReturn: false)
        transientMotionGate.invalidate()
        interactionCollisionBudget.cancel()
        interactionMotionWindow = nil
    }

    /// Starts the complete reward beat: chime now, then the visual drop at t=350 ms.
    func performCompletionDrop(_ descriptor: PebbleDescriptor) {
        if enqueue(descriptor, delay: Constants.Jar.dropSpawnDelay) {
            soundSynth.playCompletionChime()
        }
    }

    func performCompletionDrop(_ descriptors: [PebbleDescriptor]) {
        var acceptedAny = false
        for descriptor in descriptors {
            if enqueue(
                descriptor,
                delay: Constants.Jar.dropSpawnDelay
            ) {
                acceptedAny = true
            }
        }
        if acceptedAny {
            soundSynth.playCompletionChime()
        }
    }

    /// Directional VoiceOver fallback for an interaction that is normally
    /// driven by physical tilt. It remains deterministic and never randomizes
    /// the vertical component.
    func nudge(
        horizontal direction: CGFloat,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard direction.isFinite else { return }
        let safeDirection = min(max(direction, -1), 1)
        let pebbles = gesturePebbles
        guard abs(safeDirection) > 0.01,
              !pebbles.isEmpty,
              nudgeRateLimiter.accepts(
                uptime: uptime,
                cooldown: Constants.Jar.nudgeCooldown
              )
        else { return }
        beginInteractionMotionWindow(uptime: uptime)
        // VoiceOver's "left" and "right" stay the screen's; the small lift
        // is against gravity (F3), straight up for an upright phone.
        let up = gestureFrame.up
        for pebble in pebbles {
            // SpriteKit's mass grows with the jar scale; the impulse grows
            // with it, so a nudge moves every jar the same.
            let massScale = pebble.xScale * pebble.xScale
            let lift = Constants.Jar.shakeVerticalImpulseMin * 0.25 * massScale
            pebble.physicsBody?.applyImpulse(CGVector(
                dx: safeDirection * Constants.Jar.shakeHorizontalImpulse * massScale + up.dx * lift,
                dy: up.dy * lift
            ))
        }
        playSensoryFeedback(
            trigger: .tap,
            samples: pebbles.map {
                JarSensorySample(radius: Double($0.sensoryRadius), coupling: 0.45)
            },
            strength: 0.55,
            userInitiated: true
        )
    }

    /// Turns one deliberate, rate-limited device shake into a bounded impulse
    /// across the live stones. Equal impulses let SpriteKit's radius-derived
    /// body mass make large aggregates visibly lag behind smaller gems.
    @discardableResult
    func shakePebbles(strength proposedStrength: CGFloat, horizontal direction: CGFloat) -> Bool {
        guard proposedStrength.isFinite, direction.isFinite else { return false }
        let strength = min(max(proposedStrength, 0), 1)
        let pebbles = gesturePebbles
        guard strength > 0, !isBakeInProgress, !pebbles.isEmpty else { return false }

        let now = interactionClock()
        guard now - lastShakeUptime >= Constants.Jar.deviceShakeCooldown else { return false }
        lastShakeUptime = now

        let centroid = CGPoint(
            x: pebbles.reduce(CGFloat.zero) { $0 + $1.position.x }
                / CGFloat(pebbles.count),
            y: pebbles.reduce(CGFloat.zero) { $0 + $1.position.y }
                / CGFloat(pebbles.count)
        )
        beginInteractionMotionWindow(uptime: now)
        // F3: the shaken pile keeps the ordinary damping through a turn
        // until it rests (`isShakenPileSettling`).
        isShakenPileSettling = true
        finishActiveTapMotion(forceReturn: false)
        transientMotionGate.invalidate()
        let crowdScale = min(
            1,
            max(
                TapResponse.minimumCrowdEnergyScale,
                sqrt(TapResponse.fullEnergyBodyCount / CGFloat(pebbles.count))
            )
        )
        // F3: the throw is up against gravity and sideways across it (the
        // screen's axes for an upright phone). The shake's screen-sideways
        // direction is taken along the across axis; held sideways, where
        // it runs along gravity instead, each gem picks its own side.
        let frame = gestureFrame
        let safeDirection = min(max(direction * frame.across.dx, -1), 1)
        let horizontalImpulse = Constants.Jar.shakeHorizontalImpulse
            * (0.78 + strength * 0.72) * crowdScale
        let verticalImpulse = (
            Constants.Jar.shakeVerticalImpulseMin
                + (Constants.Jar.shakeVerticalImpulseMax
                    - Constants.Jar.shakeVerticalImpulseMin) * strength
        ) * crowdScale
        for (index, pebble) in pebbles.enumerated() {
            guard let body = pebble.physicsBody else { continue }
            let variation = deterministicVariation(
                for: pebble.descriptor.id,
                salt: index &+ 97
            )
            let fallbackDirection: CGFloat = variation >= 0 ? 1 : -1
            let primaryDirection = abs(safeDirection) >= 0.12
                ? safeDirection
                : fallbackDirection
            let localDirection = min(
                max(primaryDirection * 0.86 + variation * 0.24, -1),
                1
            )
            body.isResting = false
            body.linearDamping = Constants.Jar.linearDamping
            body.usesPreciseCollisionDetection = !pebble.hasLanded
            // The policy's sideways and vertical ceilings apply in the
            // gravity frame (across, up), then turn back to the scene.
            let frameVelocity = JarShakeVelocityPolicy.velocity(
                current: frame.components(of: body.velocity),
                impulse: CGVector(
                    dx: localDirection * horizontalImpulse,
                    dy: verticalImpulse * (0.86 + abs(variation) * 0.14)
                ),
                // The unscaled mass: a jar of large young gems shakes like
                // the shipping jar (D4 is presentation only).
                mass: pebble.presentationMass
            )
            body.velocity = frame.vector(from: frameVelocity)
        }
        playTapCaustic(at: centroid, expands: !reduceMotion)
        playSensoryFeedback(
            trigger: .shake,
            samples: pebbles.map {
                JarSensorySample(radius: Double($0.sensoryRadius), coupling: 1)
            },
            strength: Double(strength),
            userInitiated: true
        )
        return true
    }

    /// A hold inspects only the gem under the pointer. Unlike a tap on sparse
    /// glass, it must not substitute a nearby crystal, wake physics, or consume
    /// the tap cooldown. Growing time gems have the same breakdown destination.
    func inspectableAggregateID(at point: CGPoint) -> UUID? {
        guard !isBakeInProgress,
              makeJarPath(in: outerJarRect).contains(point),
              let pebble = nearestPhysicalPebble(to: point, among: gesturePebbles),
              pebble.descriptor.isAggregate || pebble.descriptor.isTimeProjection,
              hypot(pebble.position.x - point.x, pebble.position.y - point.y)
                <= pebble.radius + TapResponse.aggregateInspectionHitPadding
        else { return nil }
        return pebble.descriptor.id
    }

    private func nearestPhysicalPebble(to point: CGPoint, among pebbles: [PebbleNode]) -> PebbleNode? {
        pebbles.filter { $0.physicsBody != nil }.min { lhs, rhs in
            let lhsDistance = hypot(lhs.position.x - point.x, lhs.position.y - point.y) - lhs.radius
            let rhsDistance = hypot(rhs.position.x - point.x, rhs.position.y - point.y) - rhs.radius
            if abs(lhsDistance - rhsDistance) > 0.001 { return lhsDistance < rhsDistance }
            return lhs.descriptor.id.uuidString < rhs.descriptor.id.uuidString
        }
    }

    /// Launches the nearest gem and lets its contacts send a physical ripple
    /// through the rest of the pile.
    ///
    /// This is deliberately a presentation-only interaction: it does not add,
    /// remove, land, aggregate, or otherwise mutate the study records represented
    /// by the bodies. The return value makes the cooldown behavior testable and
    /// lets accessibility callers use the exact same path as a touch.
    @discardableResult
    func bouncePebbles(at proposedPoint: CGPoint? = nil) -> Bool {
        lastAcceptedTapSelection = nil
        let now = interactionClock()
        let pebbles = gesturePebbles
        guard !isBakeInProgress, !pebbles.isEmpty else { return false }

        // VoiceOver and keyboard activation do not provide a touch point. Use
        // the visible pile's centroid so those paths still get the same local
        // response instead of shaking every body in the bottle.
        let centroid = CGPoint(
            x: pebbles.reduce(CGFloat.zero) { $0 + $1.position.x }
                / CGFloat(pebbles.count),
            y: pebbles.reduce(CGFloat.zero) { $0 + $1.position.y }
                / CGFloat(pebbles.count)
        )
        let origin = proposedPoint ?? centroid
        guard makeJarPath(in: outerJarRect).contains(origin) else { return false }

        let influenceRadius = min(
            TapResponse.maximumInfluenceRadius,
            max(
                TapResponse.minimumInfluenceRadius,
                interiorRect.width * TapResponse.influenceRadiusFraction
            )
        )
        let physicalPebbles = pebbles.filter { $0.physicsBody != nil }
        guard let primaryPebble = nearestPhysicalPebble(to: origin, among: physicalPebbles)
        else { return false }

        var impacts: [LocalTapImpact] = physicalPebbles.compactMap { pebble in
            guard pebble.physicsBody != nil else { return nil }
            let dx = pebble.position.x - origin.x
            let dy = pebble.position.y - origin.y
            let centerDistance = hypot(dx, dy)
            let surfaceDistance = max(0, centerDistance - pebble.radius)
            let normalizedDistance = min(surfaceDistance / influenceRadius, 1)
            let remaining = 1 - normalizedDistance
            let strength = remaining * remaining
            guard strength >= TapResponse.minimumLocalStrength else { return nil }
            return LocalTapImpact(
                pebble: pebble,
                strength: strength,
                horizontalDirection: centerDistance > 0.001 ? dx / centerDistance : 0
            )
        }

        // The bottle is presented as one interactive object. A tap inside it
        // must therefore never acknowledge success while leaving every gem
        // still. Promote the nearest physical gem to a readable minimum even
        // when the tap landed on sparse glass or a non-physical backdrop.
        let primaryDX = primaryPebble.position.x - origin.x
        let primaryDY = primaryPebble.position.y - origin.y
        let primaryDistance = hypot(primaryDX, primaryDY)
        let primaryDirection = primaryDistance > 0.001 ? primaryDX / primaryDistance : 0
        if let primaryIndex = impacts.firstIndex(where: {
            $0.pebble.descriptor.id == primaryPebble.descriptor.id
        }) {
            let current = impacts[primaryIndex]
            impacts[primaryIndex] = LocalTapImpact(
                pebble: current.pebble,
                strength: max(current.strength, TapResponse.minimumPrimaryStrength),
                horizontalDirection: current.horizontalDirection
            )
        } else {
            impacts.append(LocalTapImpact(
                pebble: primaryPebble,
                strength: TapResponse.minimumPrimaryStrength,
                horizontalDirection: primaryDirection
            ))
        }

        guard now - lastTapBounceUptime >= TapResponse.cooldown else { return false }
        lastTapBounceUptime = now

        let directHitDistance = hypot(
            primaryPebble.position.x - origin.x,
            primaryPebble.position.y - origin.y
        )
        let inspectableAggregateID = proposedPoint != nil
            && primaryPebble.descriptor.isAggregate
            && directHitDistance
                <= primaryPebble.radius + TapResponse.aggregateInspectionHitPadding
            ? primaryPebble.descriptor.id
            : nil
        lastAcceptedTapSelection = JarAcceptedTapSelection(
            pebbleID: primaryPebble.descriptor.id,
            inspectableAggregateID: inspectableAggregateID
        )

        // F3: launched up against gravity, sideways across it (the
        // screen's axes for an upright phone).
        let frame = gestureFrame
        let horizontalDirection = tapLaunchHorizontalDirection(
            for: primaryPebble,
            origin: origin,
            pileCentroid: centroid,
            frame: frame
        )

        beginInteractionMotionWindow(uptime: now)
        finishActiveTapMotion(forceReturn: true)
        beginTapPresentationTracking(primary: primaryPebble)
        let activeTapSequence = transientMotionGate.begin()
        guard let primaryImpact = impacts.first(where: {
            $0.pebble.descriptor.id == primaryPebble.descriptor.id
        }), let primaryBody = primaryPebble.physicsBody else {
            transientMotionGate.invalidate()
            return false
        }

        let upwardRoom = containmentRoom(
            from: primaryPebble.position,
            radius: primaryPebble.radius,
            along: frame.up
        )
        let launchPlan = JarTapLaunchPolicy.plan(
            radius: primaryPebble.radius,
            strength: primaryImpact.strength,
            upwardRoom: upwardRoom
        )
        let spinVariation = deterministicVariation(
            for: primaryPebble.descriptor.id,
            salt: 1
        )
        let desiredVelocity = frame.vector(from: CGVector(
            dx: min(
                TapResponse.maximumHorizontalVelocity,
                max(
                    -TapResponse.maximumHorizontalVelocity,
                    launchPlan.horizontalVelocity * horizontalDirection
                )
            ),
            dy: min(
                TapResponse.maximumVerticalVelocity,
                launchPlan.verticalVelocity
            )
        ))
        let desiredAngularVelocity = min(
            TapResponse.maximumAngularVelocity,
            max(
                -TapResponse.maximumAngularVelocity,
                spinVariation * TapResponse.maximumAngularVelocity
            )
        )

        // Only the selected gem receives a launch. Neighbours keep their own
        // velocities and are woken naturally by SpriteKit contacts, producing
        // the visible chain reaction instead of a synchronized scripted wave.
        let launchClearance = min(
            upwardRoom,
            TapResponse.maximumLaunchClearance,
            primaryPebble.radius * TapResponse.launchClearanceRadiusFraction
        )
        primaryPebble.position.x += frame.up.dx * launchClearance
        primaryPebble.position.y += frame.up.dy * launchClearance
        primaryBody.isDynamic = true
        primaryBody.isResting = false
        primaryBody.linearDamping = TapResponse.flightDamping
        primaryBody.usesPreciseCollisionDetection = true
        primaryBody.velocity = desiredVelocity
        primaryBody.angularVelocity = desiredAngularVelocity
        activeTapMotion = ActiveTapMotion(
            sequence: activeTapSequence,
            pebbleID: primaryPebble.descriptor.id,
            up: frame.up
        )

        let tapKicks = [
            primaryPebble.descriptor.id: TapKick(
                velocity: desiredVelocity,
                angularVelocity: desiredAngularVelocity
            )
        ]

        // The jar's intentionally gentle gravity would otherwise let the gem
        // float. Start a decisive return after the readable launch window; any
        // collisions before then remain entirely owned by SpriteKit.
        scheduleTapReturn(
            for: primaryPebble,
            sequence: activeTapSequence,
            returnSpeed: launchPlan.returnVelocity,
            up: frame.up,
            delay: TapResponse.returnDelay,
            remainingFrameDeferrals: TapResponse.maximumReturnFrameDeferrals
        )

        pendingTapKick = PendingTapKick(
            sequence: activeTapSequence,
            kicks: tapKicks,
            remainingReinforcementFrames: TapResponse.reinforcementFrameCount,
            remainingFlightFrames: TapResponse.minimumFlightFrameCount
        )
        playTapCaustic(at: origin, expands: !reduceMotion)
        playSensoryFeedback(
            trigger: .tap,
            samples: impacts.map {
                JarSensorySample(
                    radius: Double($0.pebble.sensoryRadius),
                    coupling: Double($0.strength)
                )
            },
            strength: 0.86,
            userInitiated: true
        )
        return true
    }

    /// Ends the temporary low-damping/CCD state synchronously. Delayed return
    /// callbacks are generation-fenced, so every path that supersedes a tap
    /// must normalize its body before changing that generation.
    private func finishActiveTapMotion(
        expectedSequence: UInt64? = nil,
        forceReturn: Bool
    ) {
        guard let activeTapMotion else {
            if expectedSequence == nil { pendingTapKick = nil }
            return
        }
        if let expectedSequence,
           expectedSequence != activeTapMotion.sequence {
            return
        }

        if let pebble = livePebbles.first(where: {
            $0.descriptor.id == activeTapMotion.pebbleID
        }), let body = pebble.physicsBody {
            body.linearDamping = Constants.Jar.linearDamping
            body.usesPreciseCollisionDetection = !pebble.hasLanded
            if forceReturn {
                // Back along gravity (F3): the launch's up, reversed.
                let up = activeTapMotion.up
                let rising = body.velocity.dx * up.dx + body.velocity.dy * up.dy
                let returnSpeed = min(
                    TapResponse.maximumVerticalVelocity,
                    max(abs(rising), 130)
                )
                if rising > -returnSpeed {
                    body.velocity = Self.velocity(body.velocity, withComponent: -returnSpeed, along: up)
                }
                body.isResting = false
            }
        }
        if pendingTapKick?.sequence == activeTapMotion.sequence {
            pendingTapKick = nil
        }
        self.activeTapMotion = nil
    }

    private func beginTapPresentationTracking(primary: PebbleNode) {
        tapPresentationSequence &+= 1
        tapPresentationPrimaryID = primary.descriptor.id
        tapPresentationMaximumRise = 0
        tapPresentationMaximumDisplacement = 0
        tapPresentationMovedSecondaryCount = 0
        tapPresentationStartPositions = Dictionary(
            uniqueKeysWithValues: livePebbles.map {
                ($0.descriptor.id, $0.position)
            }
        )
    }

    /// Capture physics-frame positions inside SpriteKit itself. A SwiftUI task
    /// can sample too late when a high-velocity gem already crossed much of its
    /// arc, which made the UI regression test under-report visible travel.
    private func updateTapPresentationTrackingIfNeeded() {
        guard pendingTapKick != nil,
              let primaryID = tapPresentationPrimaryID,
              let primaryStart = tapPresentationStartPositions[primaryID]
        else { return }

        var movedSecondaryCount = 0
        for pebble in livePebbles {
            guard let start = tapPresentationStartPositions[pebble.descriptor.id]
            else { continue }
            if pebble.descriptor.id == primaryID {
                // The rise is along the launch's up (F3; screen up for an
                // upright phone).
                let up = activeTapMotion?.up ?? CGVector(dx: 0, dy: 1)
                tapPresentationMaximumRise = max(
                    tapPresentationMaximumRise,
                    (pebble.position.x - primaryStart.x) * up.dx
                        + (pebble.position.y - primaryStart.y) * up.dy
                )
                tapPresentationMaximumDisplacement = max(
                    tapPresentationMaximumDisplacement,
                    hypot(
                        pebble.position.x - primaryStart.x,
                        pebble.position.y - primaryStart.y
                    )
                )
            } else if hypot(
                pebble.position.x - start.x,
                pebble.position.y - start.y
            ) >= 1.5 {
                movedSecondaryCount += 1
            }
        }
        tapPresentationMovedSecondaryCount = max(
            tapPresentationMovedSecondaryCount,
            movedSecondaryCount
        )
    }

    /// Aim through the pile when possible so the primary body meets another
    /// gem instead of travelling into empty glass. An edge tap still pushes
    /// away from the finger, and available wall room always wins as a safety
    /// fallback.
    private func tapLaunchHorizontalDirection(
        for pebble: PebbleNode,
        origin: CGPoint,
        pileCentroid: CGPoint,
        frame: JarGestureFrame
    ) -> CGFloat {
        // Offsets and room are measured across gravity (F3): the screen's x
        // for an upright phone.
        let across = frame.across
        let touchOffset = (pebble.position.x - origin.x) * across.dx
            + (pebble.position.y - origin.y) * across.dy
        let pileOffset = (pileCentroid.x - pebble.position.x) * across.dx
            + (pileCentroid.y - pebble.position.y) * across.dy
        let meaningfulOffset = max(pebble.radius * 0.18, 2)
        var direction: CGFloat
        if abs(touchOffset) >= meaningfulOffset {
            direction = touchOffset >= 0 ? 1 : -1
        } else if abs(pileOffset) >= meaningfulOffset {
            direction = pileOffset >= 0 ? 1 : -1
        } else {
            direction = deterministicVariation(
                for: pebble.descriptor.id,
                salt: 0
            ) >= 0 ? 1 : -1
        }

        let forwardRoom = containmentRoom(from: pebble.position, radius: pebble.radius, along: across)
        let backwardRoom = containmentRoom(
            from: pebble.position,
            radius: pebble.radius,
            along: CGVector(dx: -across.dx, dy: -across.dy)
        )
        let preferredRoom = direction > 0 ? forwardRoom : backwardRoom
        let oppositeRoom = direction > 0 ? backwardRoom : forwardRoom
        if preferredRoom < min(pebble.radius * 2, oppositeRoom * 0.45) {
            direction *= -1
        }
        return direction
    }

    /// Starts the downward half only after SpriteKit has presented the compact
    /// upward kick. This uses the pending simulated-frame budget as the source
    /// of truth, so a temporarily busy main thread cannot collapse the visible
    /// hop while wall-clock timers continue advancing.
    private func scheduleTapReturn(
        for pebble: PebbleNode,
        sequence: UInt64,
        returnSpeed: CGFloat,
        up: CGVector,
        delay: TimeInterval,
        remainingFrameDeferrals: Int
    ) {
        let pebbleID = pebble.descriptor.id
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            [weak self, weak pebble] in
            guard let self,
                  self.transientMotionGate.accepts(sequence),
                  let pebble,
                  pebble.parent != nil,
                  !pebble.isRemovedForBake,
                  let body = pebble.physicsBody
            else { return }

            if remainingFrameDeferrals > 0,
               let pendingTapKick = self.pendingTapKick,
               pendingTapKick.sequence == sequence,
               pendingTapKick.remainingFlightFrames > 0,
               pendingTapKick.kicks[pebbleID] != nil {
                self.scheduleTapReturn(
                    for: pebble,
                    sequence: sequence,
                    returnSpeed: returnSpeed,
                    up: up,
                    delay: TapResponse.returnFrameRetryDelay,
                    remainingFrameDeferrals: remainingFrameDeferrals - 1
                )
                return
            }

            if self.pendingTapKick?.sequence == sequence {
                self.pendingTapKick = nil
            }
            // Back along gravity (F3): straight down for an upright phone.
            let desiredReturnVelocity = -returnSpeed
            let rising = body.velocity.dx * up.dx + body.velocity.dy * up.dy
            if rising > desiredReturnVelocity {
                body.isResting = false
                body.linearDamping = TapResponse.settlingDamping
                body.velocity = Self.velocity(body.velocity, withComponent: desiredReturnVelocity, along: up)
            }

            DispatchQueue.main.asyncAfter(
                deadline: .now() + TapResponse.restoreDampingDelay
            ) { [weak self] in
                guard let self,
                      self.transientMotionGate.accepts(sequence)
                else { return }
                self.finishActiveTapMotion(
                    expectedSequence: sequence,
                    forceReturn: false
                )
            }
        }
    }

    private func deterministicVariation(for id: UUID, salt: Int) -> CGFloat {
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in id.uuidString.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        hash ^= transientMotionGate.generation &* 0x9E37_79B9_7F4A_7C15
        hash ^= UInt64(truncatingIfNeeded: salt) &* 0xBF58_476D_1CE4_E5B9
        return CGFloat(hash % 2_001) / 1_000 - 1
    }

    private func playTapCaustic(at point: CGPoint, expands: Bool) {
        let safePoint = CGPoint(
            x: min(
                max(point.x, interiorRect.minX + TapResponse.causticRadius),
                interiorRect.maxX - TapResponse.causticRadius
            ),
            y: min(
                max(point.y, interiorRect.minY + TapResponse.causticRadius),
                interiorRect.maxY - TapResponse.causticRadius
            )
        )
        tapCausticNode.removeAction(forKey: ActionKey.tapCaustic)
        tapCausticNode.position = safePoint
        tapCausticNode.isHidden = false
        tapCausticNode.alpha = 0.62
        tapCausticNode.setScale(expands ? 0.44 : 0.84)
        let action: SKAction = expands
            ? .group([
                .scale(to: 1.22, duration: 0.38),
                .fadeOut(withDuration: 0.38)
            ])
            : .sequence([
                .wait(forDuration: 0.06),
                .fadeOut(withDuration: 0.16)
            ])
        // Hidden at rest: a transparent shape node still costs draws.
        tapCausticNode.run(.sequence([action, .hide()]), withKey: ActionKey.tapCaustic)
    }

    private func playReducedMotionHighlight() {
        reducedMotionHighlightNode.removeAction(forKey: ActionKey.reducedMotionHighlight)
        reducedMotionHighlightNode.alpha = 0
        reducedMotionHighlightNode.isHidden = false
        reducedMotionHighlightNode.run(
            .sequence([
                .fadeAlpha(to: 1, duration: 0.07),
                .wait(forDuration: 0.06),
                .fadeOut(withDuration: 0.14),
                .hide()
            ]),
            withKey: ActionKey.reducedMotionHighlight
        )
    }

    /// Applies a safe gravity vector set directly (Catalyst's drag, tests,
    /// the Debug frame probe). Invalid values are ignored and extreme
    /// inputs are clamped before reaching SpriteKit; the light follows its
    /// dx. Core Motion's samples go through `setGravityReading` (F3).
    func setGravityVector(
        _ proposed: CGVector,
        smoothing: Bool = true,
        wakesSimulation: Bool = false
    ) {
        guard let clamped = JarTiltMath.clamped(proposed) else { return }
        let next: CGVector
        if smoothing {
            next = JarTiltMath.smoothed(
                from: appliedGravityVector,
                toward: clamped,
                fraction: Constants.Jar.gravitySmoothingFactor
            )
        } else {
            next = clamped
        }
        guard hypot(
            next.dx - appliedGravityVector.dx,
            next.dy - appliedGravityVector.dy
        ) > 0.01 else { return }
        appliedReading = nil
        poseReading = nil
        applyGravity(next, lightHorizontal: next.dx, wakesSimulation: wakesSimulation)
    }

    /// F3 (Docs/JarOrientationGravity.md): applies one Core Motion gravity
    /// reading. The reading is smoothed — not the mapped gravity, which the
    /// flat-phone blend moves up to about 7 times faster than the sensor —
    /// and mapped to the jar's gravity (`JarGravityMapping`: toward the
    /// physically lowest screen edge, sideways and upward included; the
    /// mouth stays physically closed). The light follows the sensed
    /// sideways part, so a phone on a desk keeps the default gravity while
    /// its glints still follow a tilt. The first reading after a reset (or
    /// a directly set gravity) stands as it is.
    ///
    /// The sensed reading also feeds the slow pose average (`poseReading`).
    /// A resting jar whose pose average turned from the pose its pile
    /// settled under, turning the jar's gravity with it
    /// (`JarGravityMapping.needsResettle`), wakes through one bounded
    /// interaction window (settle 3 s, hard stop 5 s), so the pile
    /// re-settles under the new gravity. An awake jar whose phone turns
    /// more than 15° from the pose its pile has been following, further
    /// than it has turned so far (`JarGravityMapping.Refollow`), opens the
    /// window again from that moment (`followTurn`), so a turn late in a
    /// window never freezes the pile in mid-flight, while a swaying hand
    /// never extends it. The wake does not depend on Reduce
    /// Motion: the gems follow the phone either way. Under Reduce Motion the
    /// re-settle runs calm — raised damping for its window (damping only),
    /// no bounce, no light or effect (`isCalmResettleActive`) — unless a
    /// shaken pile is still settling.
    ///
    /// `smoothing: false` takes `sensed` as it is (the first reading after
    /// a reset, or the idle check's latest reading when the jar goes back
    /// to the full rate); `pose` is then the pose average to take with it
    /// (the idle check's own), or `sensed` itself.
    func setGravityReading(
        _ sensed: JarGravityMapping.Reading,
        smoothing: Bool = true,
        pose: JarGravityMapping.Reading? = nil
    ) {
        let next: JarGravityMapping.Reading
        if smoothing, let current = appliedReading {
            next = current.smoothed(toward: sensed, fraction: Constants.Jar.gravitySmoothingFactor)
            poseReading = (poseReading ?? current).smoothed(
                toward: sensed,
                fraction: JarTiltMath.poseFraction(updatesPerSecond: JarMotionRate.fullUpdatesPerSecond)
            )
        } else {
            next = sensed
            poseReading = pose ?? sensed
        }
        appliedReading = next
        let gravity = JarGravityMapping.gravity(for: next)
        let light = JarGravityMapping.lightHorizontal(for: next)
        if hypot(
            gravity.dx - appliedGravityVector.dx,
            gravity.dy - appliedGravityVector.dy
        ) > 0.01 {
            applyGravity(gravity, lightHorizontal: light, wakesSimulation: false)
        } else if light != appliedLightHorizontal {
            appliedLightHorizontal = light
            applyOpticalTilt(horizontal: light, uptime: tiltClock())
        }
        followTurn(to: next)
    }

    /// F3: re-settles the pile for a turn of the phone. A resting pile
    /// wakes for a turn past 30° at once, and for a smaller one (about 6°)
    /// once its slow pose average turned from the pose it settled under
    /// (`needsResettle(from:pose:current:)`, review S1); an awake one opens its
    /// interaction window again only for a turn of the phone past 15° from
    /// the pose it has been following, and only as far as the phone turns
    /// from the pose the jar woke under (`JarGravityMapping.Refollow`,
    /// review B1). The awake check measures from the last reopening, so
    /// with the resting jar's 6° a hand swaying a few degrees each way
    /// would reopen the window on every swing and keep the physics awake
    /// indefinitely; measured on the phone and bounded by its turn, a sway
    /// never does, and a deliberate turn reopens it about once per 15° it
    /// turns (each window still settles after 3 s and stops after 5 s).
    /// Smaller turns while awake move the pile within the open window, as
    /// any tilt did before F3.
    private func followTurn(to reading: JarGravityMapping.Reading) {
        if isIdlePaused {
            guard JarGravityMapping.needsResettle(
                from: settledReading,
                pose: poseReading ?? reading,
                current: reading
            ) else { return }
            beginInteractionMotionWindow(uptime: interactionClock())
            refollow = JarGravityMapping.Refollow(wakePose: settledReading, followed: reading)
            beginCalmResettleUnderReduceMotion()
        } else if refollow.reopens(for: reading) {
            reopenInteractionMotionWindowForATurn()
        }
    }

    /// Gives the awake pile a new window from now for a turn it has not
    /// had its settle time under. Only the deadlines move: the tapped
    /// gem's flight damping and the idle observation stay as they are.
    private func reopenInteractionMotionWindowForATurn() {
        interactionMotionWindow = JarInteractionMotionWindow(openedAt: interactionClock())
        beginCalmResettleUnderReduceMotion()
    }

    /// F3, Reduce Motion: the re-settle a turn just opened (or reopened)
    /// runs calm (`isCalmResettleActive`). Without Reduce Motion nothing
    /// changes, and neither does it while a shaken pile is still settling
    /// (`isShakenPileSettling`): the shake keeps its ordinary damping.
    private func beginCalmResettleUnderReduceMotion() {
        guard reduceMotion, !isShakenPileSettling else { return }
        isCalmResettleActive = true
        for pebble in livePebbles where takesCalmResettle(pebble) {
            applyCalmResettle(to: pebble)
        }
    }

    /// Ends a calm re-settle: the pile's bodies get their ordinary awake
    /// damping back (a pile coming to rest then takes the resting damping).
    private func endCalmResettle() {
        guard isCalmResettleActive else { return }
        let calmBodies = livePebbles.filter(takesCalmResettle)
        isCalmResettleActive = false
        for pebble in calmBodies {
            pebble.physicsBody?.linearDamping = Constants.Jar.linearDamping
            pebble.physicsBody?.angularDamping = Constants.Jar.angularDamping
        }
    }

    /// Whether a body takes the calm re-settle: a gem of the resting pile.
    /// A gem still entering or falling keeps the ordinary damping (its drop
    /// behaves as before), and so does a tapped gem in flight (the tap owns
    /// its damping and spin).
    private func takesCalmResettle(_ pebble: PebbleNode) -> Bool {
        isCalmResettleActive
            && pebble.hasLanded
            && pebble.descriptor.id != activeTapMotion?.pebbleID
    }

    /// The calm re-settle's body: raised damping only (owner ruling
    /// 2026-09-29: damping, nothing else), so the pile slides and rolls to
    /// the new wall or the cap without a bounce. Friction, contacts and
    /// the body type stay as they are.
    private func applyCalmResettle(to pebble: PebbleNode) {
        guard let body = pebble.physicsBody else { return }
        body.linearDamping = Constants.Jar.calmResettleLinearDamping
        body.angularDamping = Constants.Jar.calmResettleAngularDamping
#if DEBUG
        if let tuning = Self.calmTuningOverride {
            body.linearDamping = tuning.0
            body.angularDamping = tuning.1
        }
#endif
    }
#if DEBUG
    static var calmTuningOverride: (CGFloat, CGFloat)?
#endif

    private func applyGravity(
        _ next: CGVector,
        lightHorizontal: CGFloat,
        wakesSimulation: Bool
    ) {
        appliedGravityVector = next
        physicsWorld.gravity = next
        // F3: an awake pile under a gravity off the floor may be carried
        // away from it; it counts as off the floor until it rests again
        // (`pileRestsOnTheFloor`). A resting pile stays where it settled.
        if !isIdlePaused, !JarGravityMapping.restsOnTheFloor(next) {
            awakePileLeftTheFloor = true
        }
        appliedLightHorizontal = lightHorizontal
        applyOpticalTilt(horizontal: lightHorizontal, uptime: tiltClock())
        // Core Motion delivers up to 30 updates per second. Treating every
        // sample as a new interaction used to reset both the three-second
        // settling observation and the tapped gem's low damping, so a held
        // phone could keep the jar alive forever. Sensor gravity now affects
        // only an already-open interaction window (and, F3, a resting pile
        // whose phone turned, which opens one). Catalyst's explicit drag
        // opts into waking below.
        if wakesSimulation {
            continueInteractionMotionWindow(
                uptime: interactionClock()
            )
        } else if interactionMotionWindow != nil, isPaused {
            resumeSimulation()
        }
    }

    func resetGravity() {
        setGravityVector(Constants.Jar.gravityVector, smoothing: false)
        // Below the 0.01 sample step the call above keeps the old vector;
        // a reset is exact whatever the last sample was.
        appliedReading = nil
        appliedLightHorizontal = 0
        appliedGravityVector = Constants.Jar.gravityVector
        physicsWorld.gravity = Constants.Jar.gravityVector
        poseReading = nil
        // A resting jar returns its light exactly to the level position.
        updateOpticalTilt(horizontal: appliedLightHorizontal)
        // An awake pile follows the default gravity like a turn to it: a
        // reset is one event, not a sway, so its window opens whatever the
        // pile has followed before, and later turns are measured from the
        // default gravity as from a new wake. A resting one stays frozen in
        // its settled pose (share support and the next wake judge by that
        // pose), and nothing wakes it here. While the app is not active
        // (review B2) the SKView does not step the scene, so no window
        // opens: its deadlines would run out unseen and the first frame back
        // would freeze the pile wherever it was. The pile then finishes its
        // move under the ordinary idle lifecycle when the app is back (the
        // gravity the motion brings back decides where), and the idle
        // observation does not count the time the scene did not step
        // (`shiftDeadlinesOverASteppingGap`).
        guard !isIdlePaused, hostIsActive else { return }
        let followed = refollow.followed
        refollow = JarGravityMapping.Refollow(wakePose: .flat)
        if JarGravityMapping.needsRefollow(from: followed, to: .flat) {
            reopenInteractionMotionWindowForATurn()
        }
    }

    /// Idle tilt (Docs/GemExperienceDesign.md §7.13). While the jar rests,
    /// its physics is paused and its render loop stops (jar-01), so a jar on
    /// a desk costs no frames. Tilt moves the glints and the glass, so while
    /// idle the light follows the phone in steps larger than
    /// `idleTiltRenderThreshold`, at most `idleTiltFramesPerSecond` times a
    /// second: a deliberate tilt still sparkles at once (the step restarts
    /// the render loop and full-rate motion for `motionWakeHold`), while
    /// the sensor noise of a phone held still draws nothing. An awake jar
    /// follows every sample, as before.
    static let idleTiltRenderThreshold: CGFloat = JarTiltMath.idleLightThreshold
    static let idleTiltFramesPerSecond: Double = 30
    /// Clock of the idle tilt gate and of the render loop's redraw and
    /// motion holds (tests inject one).
    var tiltClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Clock of the interaction window (its settle and hard stop), the
    /// shake and tap cooldowns and the drop queue: monotonic uptime.
    /// Tests that drive SpriteKit's frames themselves inject the frames'
    /// own time, so a window closes after the same simulated time whatever
    /// the machine's load.
    var interactionClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var lastIdleTiltUptime: TimeInterval = -.greatestFiniteMagnitude
    /// Light changes made while idle — each one is a frame SpriteKit draws
    /// for a paused jar (tests and the Debug frame probe).
    private(set) var idleTiltFrameCount = 0

    private func applyOpticalTilt(horizontal: CGFloat, uptime: TimeInterval) {
#if DEBUG && targetEnvironment(simulator)
        if JarFrameProbe.disablesIdleTiltGate {
            updateOpticalTilt(horizontal: horizontal)
            return
        }
#endif
        if isIdlePaused {
            guard abs(opticalFraction(horizontal: horizontal) - opticalTiltFraction)
                    > Self.idleTiltRenderThreshold,
                  uptime - lastIdleTiltUptime >= 1 / Self.idleTiltFramesPerSecond - 0.004
            else { return }
            lastIdleTiltUptime = uptime
            let drawn = opticalTiltFraction
            updateOpticalTilt(horizontal: horizontal)
            // A tilt that moved the light keeps the jar drawing and
            // listening closely for a moment.
            if opticalTiltFraction != drawn {
                requestRedraw(for: Self.motionWakeHold)
                holdFullRateMotion()
            }
            return
        }
        updateOpticalTilt(horizontal: horizontal)
    }

    private func opticalFraction(horizontal: CGFloat) -> CGFloat {
        reduceMotion ? CGFloat.zero : JarTiltMath.lightFraction(horizontal: horizontal)
    }

    /// Reflections move a few points opposite the sensed gravity, producing a
    /// lens-like parallax response without rotating text or the whole screen.
    /// Reduce Motion removes this simulated depth while keeping physics stable.
    private func updateOpticalTilt(horizontal: CGFloat) {
        let fraction = opticalFraction(horizontal: horizontal)
        // Unchanged light: touch no node, so a paused jar stays undrawn.
        guard fraction != opticalTiltFraction else { return }
        if isIdlePaused { idleTiltFrameCount &+= 1 }
        opticalTiltFraction = fraction
        glassHighlightNode.position.x = outerJarRect.midX + fraction * 6
        backGlassNode.position.x = fraction * -1.6
        mouthDepthNode.position.x = fraction * -0.55
        innerRimNode.position.x = fraction * 0.35
        updateCollarTilt(fraction)
        livePebbles.forEach { $0.updatePresentationLighting(horizontal: fraction) }
        // A resting jar's render loop is stopped: draw the new light.
        if isIdlePaused { requestRedraw() }
    }

    func resumeSimulation() {
        if isPaused { isPaused = false }
        if isIdlePaused {
            isIdlePaused = false
            onIdlePauseChanged?(false)
            // Samples the idle gate held back are caught up at once.
            updateOpticalTilt(horizontal: appliedLightHorizontal)
            // F3: the woken pile starts from the pose it settled under,
            // and leaves the floor if it lay off it or the live gravity
            // now pulls it off.
            refollow = JarGravityMapping.Refollow(wakePose: settledReading)
            awakePileLeftTheFloor = !JarGravityMapping.restsOnTheFloor(settledGravityVector)
                || !JarGravityMapping.restsOnTheFloor(appliedGravityVector)
        }
        resetIdleObservation()
        // Landing, fusion, tap, shake, content changes: the render loop and
        // full-rate motion come back in this same turn.
        updateRenderLoop(now: tiltClock())
    }

    // MARK: Render loop and motion demand (jar-01, §7.13)

    /// Draws the resting jar again for `hold` seconds without waking its
    /// physics: a light-only change (tilt, a setting, a new gem bed), a view
    /// that must show the settled frame (a new SKView, a return to the
    /// foreground) or a snapshot. An awake jar renders anyway.
    func requestRedraw(for hold: TimeInterval = JarScene.redrawHold) {
        let now = tiltClock()
        redrawUntil = max(redrawUntil, now + max(0, hold))
        updateRenderLoop(now: now)
    }

    /// Keeps device motion at the full rate for `hold` seconds while the jar
    /// rests: after a tilt that moved the light, or the first peak of a
    /// shake (its reversal must not fall between idle samples).
    func holdFullRateMotion(for hold: TimeInterval = JarScene.motionWakeHold) {
        let now = tiltClock()
        motionWakeUntil = max(motionWakeUntil, now + max(0, hold))
        updateRenderLoop(now: now)
    }

    /// Resolves the render loop and the motion demand from the idle pause
    /// and the open holds, applies them, and schedules the check that ends
    /// the holds (a paused scene gets no `update(_:)` to do it).
    private func updateRenderLoop(now: TimeInterval) {
        var paused = isIdlePaused && now >= redrawUntil
        var fullRate = !isIdlePaused || now < motionWakeUntil
#if DEBUG && targetEnvironment(simulator)
        if JarIdleEnergyDebug.keepsRestingJarAwake {
            paused = false
            fullRate = true
        }
#endif
        isRenderLoopPaused = paused
        applyRenderLoopState()
        if fullRateMotionDemand.value != fullRate {
            fullRateMotionDemand.send(fullRate)
        }
        let deadline = max(redrawUntil, motionWakeUntil)
        if isIdlePaused, now < deadline {
            scheduleRenderLoopCheck(after: deadline - now)
        }
    }

    /// Applies the render loop state to the SKView again. SwiftUI owns the
    /// view and may re-create or update it (for example when its frame
    /// rate changes with Low Power Mode); the owner calls this after such a
    /// change so a resting jar's stopped loop never silently restarts
    /// (jar-01).
    func reassertRenderLoopState() {
        applyRenderLoopState()
    }

    /// The SKView un-pauses its scene together with itself (measured), so a
    /// light-only redraw re-freezes the resting physics in the same turn,
    /// before any frame can step it.
    private func applyRenderLoopState() {
        if let view, view.isPaused != isRenderLoopPaused {
            view.isPaused = isRenderLoopPaused
        }
        if isIdlePaused, !isPaused {
            isPaused = true
        }
    }

    private func scheduleRenderLoopCheck(after delay: TimeInterval) {
        guard !isRenderLoopCheckScheduled else { return }
        isRenderLoopCheckScheduled = true
        DispatchQueue.main.asyncAfter(
            deadline: .now() + min(max(delay, 0.02), 1)
        ) { [weak self] in
            guard let self else { return }
            self.isRenderLoopCheckScheduled = false
            self.updateRenderLoop(now: self.tiltClock())
        }
    }

#if DEBUG
    /// Deterministic seam: re-resolves the render loop and the motion demand
    /// at the injected `tiltClock`, as the scheduled check would.
    func evaluateRenderLoopForTesting() {
        updateRenderLoop(now: tiltClock())
    }
#endif

    private func beginInteractionMotionWindow(uptime: TimeInterval) {
        // A tap, shake or VoiceOver action takes the jar over from a calm
        // re-settle and behaves as it always has (a turn from rest begins
        // its calm re-settle again after this).
        endCalmResettle()
        interactionMotionWindow = JarInteractionMotionWindow(openedAt: uptime)
        resumeSimulation()
    }

    /// Continues an explicit pointer drag without resetting the settling
    /// sample on every event. A new drag still opens a complete window and can
    /// wake a previously settled Catalyst scene.
    private func continueInteractionMotionWindow(uptime: TimeInterval) {
        endCalmResettle()
        let wasActive = interactionMotionWindow != nil
        interactionMotionWindow = JarInteractionMotionWindow(openedAt: uptime)
        if isPaused || isIdlePaused {
            resumeSimulation()
        } else if !wasActive {
            resetIdleObservation()
        }
    }

    override func update(_ currentTime: TimeInterval) {
        super.update(currentTime)
#if DEBUG && targetEnvironment(simulator)
        JarFrameProbe.shared?.sceneUpdated()
#endif
        refreshLightEdgeFade()
        let uptime = interactionClock()
        shiftDeadlinesOverASteppingGap(currentTime: currentTime, uptime: uptime)
        lastSceneUpdateTime = currentTime
        lastSceneUpdateUptime = uptime
        finishTimeAbsorptions(at: currentTime)
        // Reuse this frame's live bodies only until a fusion, a scale
        // change or a drop can call out and replace the chamber.
        let bodies = livePebbles
        let eligible = bodies.filter { $0.descriptor.participatesInBake }
        let capacity = StrataMath.capacityUnits(pebbleRadii: eligible.lazy.map { Double($0.localRadius) })
        if capacity >= Constants.Jar.aggregateCapacityUnits {
            isCapacityReliefActive = true
        } else if capacity <= Constants.Jar.postAggregateCapacityUnits {
            isCapacityReliefActive = false
        }
        let needsFusion = !isBakeInProgress && needsAggregation(in: eligible)
        var needsRefresh = needsFusion && beginBakeIfNeeded(force: false, in: eligible)
        hasRenderedFrame = true
        if appliesScheduledJarScale, let scheduled = scheduledJarScale {
            applyJarScale(scheduled, animated: true)
            needsRefresh = true
        }
        // A fusion waiting for a landing or a retry still owns the
        // queue. Nothing can have landed since the check just above.
        if let now = readyDropUptime(), needsRefresh || !needsFusion {
            processReadyDrop(at: now, recheckFusion: needsRefresh)
            needsRefresh = true
        }
        publishPhysicalContentChangeIfNeeded(in: needsRefresh ? nil : bodies)
        updateRareTwinkles()
        updateGemTwinkles(now: currentTime)
        if abs(currentTime - lastPileLightRefresh) >= 0.5 {
            lastPileLightRefresh = currentTime
            refreshPileLight()
            publishSettledPileTop()
        }
        updateIdlePause(
            currentTime: currentTime,
            uptime: uptime
        )
    }

    /// F3 (review B2): time the scene did not step never counts toward a
    /// deadline. SpriteKit stops stepping while the app is inactive or in
    /// the background (the SKView pauses itself) or the view is off screen,
    /// while the interaction window runs on uptime and the idle
    /// observation, the landing fallback and the entry ritual's timeout on
    /// the frames' own clock, which both jump over such a gap. Unshifted,
    /// the first frame back could find the window's hard stop (or the idle
    /// observation's three seconds) long passed and freeze a pile in the
    /// middle of its move. A window opened during the gap counts from its
    /// opening; the jar's own idle pause resets the idle observation when
    /// it wakes, so no gap is counted for it.
    private func shiftDeadlinesOverASteppingGap(currentTime: TimeInterval, uptime: TimeInterval) {
        let frameGap = currentTime - lastSceneUpdateTime
        if lastSceneUpdateTime > 0, frameGap.isFinite, frameGap > Self.steppingGap {
            if let started = idleSampleStartedAt { idleSampleStartedAt = started + frameGap }
            for index in pendingTimeAbsorptions.indices {
                pendingTimeAbsorptions[index].deadline += frameGap
            }
            for (id, since) in slowNewGemSince { slowNewGemSince[id] = since + frameGap }
            for (id, phase) in enteringPhases {
                switch phase {
                case let .clearingPile(since): enteringPhases[id] = .clearingPile(since: since + frameGap)
                case let .heldAtMouth(since): enteringPhases[id] = .heldAtMouth(since: since + frameGap)
                case .throughMouth: break
                }
            }
        }
        if let window = interactionMotionWindow, let lastUptime = lastSceneUpdateUptime {
            let windowGap = uptime - max(lastUptime, window.openedAt)
            if windowGap.isFinite, windowGap > Self.steppingGap {
                interactionMotionWindow = window.shifted(by: windowGap)
            }
        }
    }

    override func didSimulatePhysics() {
        super.didSimulatePhysics()
        updateTapPresentationTrackingIfNeeded()
        advanceEntryRituals()
        var bodies = livePebbles
        if bodies.contains(where: { !$0.hasLanded }), landRestingNewGemsIfNeeded(in: bodies) {
            // Only a landing can call back and replace the visible pile.
            bodies = livePebbles
        }
        updateCompletionDropTrackingIfNeeded()
        advancePendingTapLaunchIfNeeded()
        var hasRestingLightSource = false
        bodies.forEach { pebble in
            pebble.updatePresentationLighting(horizontal: opticalTiltFraction)
            if !pebble.descriptor.isScreenTimeObstacle, !pebble.descriptor.isTutorial,
               castsPileLight(pebble) {
                hasRestingLightSource = true
            }
        }
        // Detect departure in the physics frame instead of leaving a ghost
        // until the half-second shape refresh. Individual gem halos already
        // move with their bodies; the pile light returns after they settle.
        if !hasRestingLightSource { hidePileLight(animated: true) }
    }

#if DEBUG && targetEnvironment(simulator)
    override func didFinishUpdate() {
        super.didFinishUpdate()
        JarFrameProbe.shared?.sceneFinishedUpdate()
    }
#endif

    /// A sleeping floor contact can consume a newly assigned upward velocity
    /// during the same SpriteKit step. Reassert it for three frames, then retain
    /// only a frame-counted flight gate while SpriteKit owns every collision.
    /// This prevents a slow render loop from shortening the visible trajectory.
    private func advancePendingTapLaunchIfNeeded() {
        guard var pendingTapKick,
              transientMotionGate.accepts(pendingTapKick.sequence),
              pendingTapKick.remainingFlightFrames > 0,
              let driven = pendingTapKick.kicks.first,
              let pebble = livePebbles.first(where: {
                  $0.descriptor.id == driven.key
              }),
              !pebble.isRemovedForBake,
              let body = pebble.physicsBody
        else {
            self.pendingTapKick = nil
            return
        }

        if pendingTapKick.remainingReinforcementFrames > 0 {
            let kick = driven.value
            body.isDynamic = true
            body.isResting = false
            body.usesPreciseCollisionDetection = true
            body.linearDamping = TapResponse.flightDamping
            body.velocity = kick.velocity
            body.angularVelocity = kick.angularVelocity
            pendingTapKick.remainingReinforcementFrames -= 1
        }

        pendingTapKick.remainingFlightFrames -= 1
        self.pendingTapKick = pendingTapKick.remainingFlightFrames > 0
            ? pendingTapKick
            : nil
    }

    nonisolated func didBegin(_ contact: SKPhysicsContact) {
        MainActor.assumeIsolated {
            handleContact(contact)
        }
    }

    private func handleContact(_ contact: SKPhysicsContact) {
        let nodeA = contact.bodyA.node as? PebbleNode
        let nodeB = contact.bodyB.node as? PebbleNode
        let candidates = [nodeA, nodeB].compactMap { $0 }
        guard !candidates.isEmpty else { return }

        var deliveredLanding = false
        for pebble in candidates where !pebble.hasLanded {
            // A gem in its entry ritual never lands: its first resting
            // contact comes after the collar (F3).
            guard enteringPhases[pebble.descriptor.id] == nil else { continue }
            let otherBody = contact.bodyA.node === pebble ? contact.bodyB : contact.bodyA
            let isFloor = otherBody.categoryBitMask & JarPhysicsCategory.floor != .zero
            let otherPebble = otherBody.node as? PebbleNode
            let isSettledPebble = otherPebble?.hasLanded == true
            // F3: held sideways or upside down, the gems come to rest
            // against a wall or the invisible cap across the mouth.
            let restsOnWall = otherBody.categoryBitMask & JarPhysicsCategory.wall != .zero
                && gravityPresses(pebble, toward: contact.contactPoint)
            guard isFloor || isSettledPebble || restsOnWall else { continue }

            let downward = gravityDirection
            let velocity = pebble.physicsBody.map {
                abs($0.velocity.dx * downward.dx + $0.velocity.dy * downward.dy)
            } ?? .zero
            let impulseSpeed = contact.collisionImpulse / max(pebble.physicsBody?.mass ?? 1, 1)
            land(pebble, impactSpeed: max(velocity, impulseSpeed), at: contact.contactPoint)
            deliveredLanding = true
        }

        let contactContainsMutedPebble = candidates.contains {
            mutedLandingIDs.contains($0.descriptor.id)
        }
        if !deliveredLanding, !contactContainsMutedPebble {
            secondaryFeedback(for: contact, pebbles: candidates)
        }
    }

    private func installSceneGraph() {
        guard worldNode.parent == nil else { return }
        addChild(worldNode)
        strataRenderer.install(in: worldNode)

        jarShadowNode.name = "jar.shadow"
        backGlassNode.name = "jar.glass.back"
        mouthDepthNode.name = "jar.mouth.depth"
        wallNode.name = "jar.walls"
        floorNode.name = "jar.floor"
        glassNode.name = "jar.glass.front"
        glassHighlightNode.name = "jar.glass.highlights"
        glassPlaceholderNode.name = "jar.glass.placeholder"
        reducedMotionHighlightNode.name = "jar.reducedMotion.highlight"
        rimNode.name = "jar.glass.rim"
        innerRimNode.name = "jar.glass.innerRim"
        lidNode.name = "jar.lid"
        lidFaceNode.name = "jar.lid.face"
        lidEdgeNode.name = "jar.lid.edge"
        lidReflectionNode.name = "jar.lid.reflection"
        lidGripNode.name = "jar.lid.grip"
        tapCausticNode.name = "jar.tap.caustic"
        floorGlowNode.name = "jar.floorGlow"
        pileGlowNode.name = "jar.pileGlow"
        gemBedNode.name = "jar.gemBed"
        collarNode.name = "jar.collar"
        collarCenterNode.name = "jar.collar.center"
        collarLeftNode.name = "jar.collar.left"
        collarRightNode.name = "jar.collar.right"
        // The light that reaches past the bottle fades before the view's
        // edge (`JarLightEdgeFade`): the contact shadow and the stage light.
        [jarShadowNode, floorGlowNode, pileGlowNode, glassHighlightNode].forEach(lightEdgeFade.apply(to:))
        // Glass v2 is three pre-rendered layers (back, front, moving
        // highlights) plus the mouth rim; the former thin stroke nodes
        // (specular, warm reflection, lens shade, base arcs) are gone.
        worldNode.addChild(jarShadowNode)
        worldNode.addChild(backGlassNode)
        worldNode.addChild(mouthDepthNode)
        worldNode.addChild(wallNode)
        worldNode.addChild(floorNode)
        worldNode.addChild(entryGravityField)
        worldNode.addChild(glassNode)
        worldNode.addChild(glassHighlightNode)
        worldNode.addChild(glassPlaceholderNode)
        worldNode.addChild(reducedMotionHighlightNode)
        worldNode.addChild(collarNode)
        collarNode.addChild(collarLeftNode)
        collarNode.addChild(collarCenterNode)
        collarNode.addChild(collarRightNode)
        worldNode.addChild(rimNode)
        worldNode.addChild(innerRimNode)
        worldNode.addChild(lidNode)
        lidNode.addChild(lidFaceNode)
        lidNode.addChild(lidEdgeNode)
        lidNode.addChild(lidReflectionNode)
        lidNode.addChild(lidGripNode)
        worldNode.addChild(tapCausticNode)
        worldNode.addChild(floorGlowNode)
        worldNode.addChild(gemBedNode)
        worldNode.addChild(pileGlowNode)
        // Ordinary alpha: the bed is decoration that must survive the
        // transparent snapshot as drawn, and it sits between the floor glow
        // (below) and the pile light (above), behind every body.
        gemBedNode.blendMode = .alpha
        gemBedNode.anchorPoint = CGPoint(x: 0.5, y: 0)
        gemBedNode.zPosition = JarZPosition.strata + 0.55
        gemBedNode.isHidden = true
        pileGlowNode.blendMode = .add
        pileGlowNode.colorBlendFactor = 1
        pileGlowNode.alpha = 0
        // Behind the gem bed: the pile's light rises around the bodies and
        // through the bed's gaps, but never tints one side of the bed.
        pileGlowNode.zPosition = JarZPosition.strata + 0.52

        cameraNode.position = cameraRestPosition
        addChild(cameraNode)
        camera = cameraNode
        rebuildGeometry()
    }

    private func observeAccessibilitySettings() {
        reduceTransparencyObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let enabled = UIAccessibility.isReduceTransparencyEnabled
                self.reduceTransparency = enabled
                self.allPebbleNodes.forEach { $0.setReduceTransparency(enabled) }
                self.floorGlowNode.alpha = enabled ? 0.12 : 0.28
                self.refreshPileLight()
                self.requestRedraw()
            }
        }
        reduceMotionObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reduceMotion = UIAccessibility.isReduceMotionEnabled
            }
        }
        differentiateWithoutColorObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.differentiateWithoutColorDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setThemeMarks(GemThemeMark.isSystemEnabled)
            }
        }
        increasedContrastObserver = NotificationCenter.default.addObserver(
            forName: UIAccessibility.darkerSystemColorsStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.setIncreasedContrast(UIAccessibility.isDarkerSystemColorsEnabled)
            }
        }
    }

    /// Increase Contrast (round 14): every gem re-bakes its facet edges and
    /// every 記念石 its engraving at once, instead of at the next restore
    /// (§7.12). A resting jar draws one more settled frame.
    func setIncreasedContrast(_ enabled: Bool) {
        allPebbleNodes.forEach { $0.setIncreasedContrast(enabled) }
        requestRedraw()
    }

    /// Differentiate Without Color: every study gem and crystal re-bakes
    /// with (or without) its theme mark (§7.12). A jar resting in its idle
    /// pause draws one more settled frame so the change shows at once.
    func setThemeMarks(_ enabled: Bool) {
        allPebbleNodes.forEach { $0.setThemeMarks(enabled) }
        // A light-only change: draw it without waking the physics.
        requestRedraw()
    }

    private func rebuildGeometry() {
        guard size.width > .zero, size.height > .zero else { return }
        // A new stage size (or a new view) shows even on a resting jar.
        requestRedraw()
        let outer = outerJarRect
        if cameraNode.action(forKey: ActionKey.cameraShake) == nil {
            cameraNode.position = cameraRestPosition
        }
        let jarPath = makeJarPath(in: outer)

        jarShadowNode.path = CGPath(
            ellipseIn: CGRect(
                x: outer.minX + outer.width * 0.07,
                y: outer.minY - 15,
                width: outer.width * 0.86,
                height: 36
            ),
            transform: nil
        )
        // A light contact shadow only: the floor under the jar is lit by the
        // pile (SwiftUI stage), not a dark shelf.
        jarShadowNode.fillColor = UIColor.black.withAlphaComponent(0.20)
        jarShadowNode.strokeColor = .clear
        jarShadowNode.glowWidth = 10
        jarShadowNode.zPosition = JarZPosition.background - 2

        // Glass v2: back and front are pre-rendered per jar size (cached),
        // so the bottle is a handful of textured draws instead of a dozen
        // hairline strokes. The textures are set by `refreshGlassTextures`
        // below: baked off the main thread, at the presented size only.
        backGlassNode.path = jarPath
        backGlassNode.fillColor = .white
        backGlassNode.strokeColor = .clear
        backGlassNode.lineWidth = 0
        backGlassNode.glowWidth = 0
        backGlassNode.zPosition = JarZPosition.background

        // The aperture, rims and lid share one seated plane. A taller stage
        // must not expose the old open mouth above the closed glass face.
        let mouthCenterY = outer.maxY - 8
        let mouthRect = CGRect(
            x: outer.minX + neckInset - 1,
            y: mouthCenterY - 7,
            width: outer.width - neckInset * 2 + 2,
            height: 14
        )
        mouthDepthNode.path = CGPath(ellipseIn: mouthRect, transform: nil)
        mouthDepthNode.fillColor = JarPalette.mouthDepth
        mouthDepthNode.strokeColor = JarPalette.specular.withAlphaComponent(0.30)
        mouthDepthNode.lineWidth = 1.6
        mouthDepthNode.glowWidth = 0
        mouthDepthNode.zPosition = JarZPosition.background + 0.6

        glassNode.path = jarPath
        glassNode.fillColor = .white
        // The silhouette is carried by the thick-glass rims in the texture.
        glassNode.strokeColor = .clear
        glassNode.lineWidth = 0
        glassNode.glowWidth = 0
        glassNode.zPosition = JarZPosition.glass

        glassHighlightNode.position = CGPoint(x: outer.midX + opticalTiltFraction * 6, y: outer.midY)
        glassHighlightNode.blendMode = .add
        applyGlassHighlightBlendMode()
        fitGlassHighlights()
        glassHighlightNode.zPosition = JarZPosition.glass + 0.4

        // Plain glass until the textures are in: the back wall's tint and
        // the faint outline, in one untextured shape behind the gems.
        glassPlaceholderNode.path = jarPath
        glassPlaceholderNode.fillColor = JarPalette.color(hex: Constants.Color.glassAbsorption)
            .withAlphaComponent(0.10)
        glassPlaceholderNode.strokeColor = JarPalette.color(hex: Constants.Color.glassEdge)
            .withAlphaComponent(0.42)
        glassPlaceholderNode.lineWidth = 1.6
        glassPlaceholderNode.glowWidth = 0
        glassPlaceholderNode.zPosition = JarZPosition.background + 0.1
        refreshGlassTextures(for: outer.size)

        reducedMotionHighlightNode.path = jarPath
        reducedMotionHighlightNode.fillColor = UIColor.white.withAlphaComponent(0.11)
        reducedMotionHighlightNode.strokeColor = JarPalette.specular.withAlphaComponent(0.34)
        reducedMotionHighlightNode.lineWidth = 2.2
        reducedMotionHighlightNode.glowWidth = 1.4
        if reducedMotionHighlightNode.action(
            forKey: ActionKey.reducedMotionHighlight
        ) == nil {
            reducedMotionHighlightNode.alpha = 0
            reducedMotionHighlightNode.isHidden = true
        }
        reducedMotionHighlightNode.zPosition = JarZPosition.glass + 0.72

        rimNode.path = CGPath(
            ellipseIn: CGRect(
                x: outer.minX + neckInset - 2,
                y: mouthCenterY - 6,
                width: outer.width - neckInset * 2 + 4,
                height: 12
            ),
            transform: nil
        )
        rimNode.fillColor = .clear
        rimNode.strokeColor = JarPalette.specular.withAlphaComponent(0.70)
        rimNode.lineWidth = 1.8
        rimNode.glowWidth = 0
        rimNode.zPosition = JarZPosition.glass + 1.2

        innerRimNode.path = CGPath(
            ellipseIn: mouthRect.insetBy(dx: 4.5, dy: 3.2),
            transform: nil
        )
        innerRimNode.fillColor = .clear
        innerRimNode.strokeColor = JarPalette.warmSpecular.withAlphaComponent(0.22)
        innerRimNode.lineWidth = 0.9
        innerRimNode.glowWidth = 0
        innerRimNode.zPosition = JarZPosition.glass + 1.35

        rebuildLid()

        tapCausticNode.path = CGPath(
            ellipseIn: CGRect(
                x: -TapResponse.causticRadius,
                y: -TapResponse.causticRadius * 0.42,
                width: TapResponse.causticRadius * 2,
                height: TapResponse.causticRadius * 0.84
            ),
            transform: nil
        )
        tapCausticNode.fillColor = .clear
        tapCausticNode.strokeColor = JarPalette.warmSpecular.withAlphaComponent(0.72)
        tapCausticNode.lineWidth = 1.1
        tapCausticNode.glowWidth = 3.2
        tapCausticNode.alpha = 0
        if tapCausticNode.action(forKey: ActionKey.tapCaustic) == nil {
            tapCausticNode.isHidden = true
        }
        tapCausticNode.zPosition = JarZPosition.glass + 1.5

        rebuildCollar()

        floorGlowNode.size = CGSize(width: outer.width * 0.98, height: 72)
        floorGlowNode.position = CGPoint(x: outer.midX, y: interiorRect.minY + 4)
        floorGlowNode.color = UIColor(red: 1, green: 0.62, blue: 0.42, alpha: 1)
        floorGlowNode.colorBlendFactor = 1
        floorGlowNode.blendMode = .add
        floorGlowNode.alpha = reduceTransparency ? 0.12 : 0.28
        floorGlowNode.zPosition = JarZPosition.strata + 0.5
        refreshGemBed()

        wallNode.removeAllChildren()
        addStaticEdge(
            from: CGPoint(x: interiorRect.minX, y: interiorRect.minY),
            to: CGPoint(x: interiorRect.minX, y: shoulderStartY),
            category: JarPhysicsCategory.wall,
            parent: wallNode
        )
        addStaticEdge(
            from: CGPoint(x: interiorRect.minX, y: shoulderStartY),
            to: CGPoint(x: neckInteriorMinX, y: neckBaseY),
            category: JarPhysicsCategory.wall,
            parent: wallNode
        )
        addStaticEdge(
            from: CGPoint(x: neckInteriorMinX, y: neckBaseY),
            to: CGPoint(x: neckInteriorMinX, y: interiorRect.maxY),
            category: JarPhysicsCategory.wall,
            parent: wallNode
        )
        addStaticEdge(
            from: CGPoint(x: neckInteriorMinX, y: interiorRect.maxY),
            to: CGPoint(x: neckInteriorMaxX, y: interiorRect.maxY),
            category: JarPhysicsCategory.wall,
            parent: wallNode
        )
        addStaticEdge(
            from: CGPoint(x: neckInteriorMaxX, y: interiorRect.maxY),
            to: CGPoint(x: neckInteriorMaxX, y: neckBaseY),
            category: JarPhysicsCategory.wall,
            parent: wallNode
        )
        addStaticEdge(
            from: CGPoint(x: neckInteriorMaxX, y: neckBaseY),
            to: CGPoint(x: interiorRect.maxX, y: shoulderStartY),
            category: JarPhysicsCategory.wall,
            parent: wallNode
        )
        addStaticEdge(
            from: CGPoint(x: interiorRect.maxX, y: shoulderStartY),
            to: CGPoint(x: interiorRect.maxX, y: interiorRect.minY),
            category: JarPhysicsCategory.wall,
            parent: wallNode
        )

        renderBaseLayers()
        rebuildFloor()
        rescuePebblesInsideWalls()
    }

    private func makeJarPath(in rect: CGRect) -> CGPath {
        Self.jarPath(in: rect, neckInset: neckInset)
    }

    /// Neck inset of a bottle `width` wide (the mouth is narrower by this
    /// on both sides).
    nonisolated static func neckInset(jarWidth width: CGFloat) -> CGFloat {
        min(50, width * 0.14)
    }

    /// The bottle silhouette in `rect` (y up, like the scene). SwiftUI layers
    /// and share art flip it to draw the same bottle.
    nonisolated static func jarPath(in rect: CGRect, neckInset: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let bottomRadius = min(Constants.Jar.cornerRadius * 1.30, rect.width * 0.12)
        let shoulderDepth = min(52, rect.height * 0.13)
        let neckHeight = min(16, rect.height * 0.04)
        let mouthLeft = rect.minX + neckInset
        let mouthRight = rect.maxX - neckInset

        path.move(to: CGPoint(x: rect.minX + bottomRadius, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - bottomRadius, y: rect.minY))
        path.addCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + bottomRadius),
            control1: CGPoint(x: rect.maxX - bottomRadius * 0.34, y: rect.minY),
            control2: CGPoint(x: rect.maxX, y: rect.minY + bottomRadius * 0.34)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - shoulderDepth))
        path.addCurve(
            to: CGPoint(x: mouthRight, y: rect.maxY - neckHeight),
            control1: CGPoint(x: rect.maxX, y: rect.maxY - shoulderDepth * 0.42),
            control2: CGPoint(x: mouthRight + 12, y: rect.maxY - neckHeight - 8)
        )
        path.addLine(to: CGPoint(x: mouthRight, y: rect.maxY))
        path.addLine(to: CGPoint(x: mouthLeft, y: rect.maxY))
        path.addLine(to: CGPoint(x: mouthLeft, y: rect.maxY - neckHeight))
        path.addCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - shoulderDepth),
            control1: CGPoint(x: mouthLeft - 12, y: rect.maxY - neckHeight - 8),
            control2: CGPoint(x: rect.minX, y: rect.maxY - shoulderDepth * 0.42)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + bottomRadius))
        path.addCurve(
            to: CGPoint(x: rect.minX + bottomRadius, y: rect.minY),
            control1: CGPoint(x: rect.minX, y: rect.minY + bottomRadius * 0.34),
            control2: CGPoint(x: rect.minX + bottomRadius * 0.34, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }

    struct GlassTextures {
        let back: SKTexture
        let front: SKTexture
        let highlights: SKTexture
        /// The textures' size in points (the bottle's, rounded).
        let size: CGSize
        /// launch-perf (c): where `highlights` holds any light, in points
        /// from its bottom-left (`litRegions`). The layer draws only these.
        let highlightRegions: [CGRect]
    }

    /// One size of baked glass (launch-perf (a)): the bottle's outer size
    /// and neck inset in whole points, at the renderer's pixel scale.
    struct GlassTextureKey: Hashable, Sendable, CustomStringConvertible {
        let width: Int
        let height: Int
        let neckInset: Int
        let scale: CGFloat

        init(size: CGSize, neckInset: CGFloat, scale: CGFloat) {
            width = Int(max(1, size.width.rounded()))
            height = Int(max(1, size.height.rounded()))
            self.neckInset = Int(neckInset.rounded())
            self.scale = scale
        }

        var description: String { "\(width)x\(height)-\(neckInset)@\(scale)x" }
    }

    /// What a glass bake draws: the key's size with the exact neck inset.
    struct GlassBakeRequest: Sendable {
        let key: GlassTextureKey
        let neckInset: CGFloat

        init(size: CGSize, neckInset: CGFloat, scale: CGFloat) {
            key = GlassTextureKey(size: size, neckInset: neckInset, scale: scale)
            self.neckInset = neckInset
        }
    }

    /// Every glass bake this process ran, with its thread (tests read it).
    final class GlassBakeLedger: @unchecked Sendable {
        struct Entry: Equatable, Sendable {
            let key: GlassTextureKey
            let onMainThread: Bool
        }

        private let lock = NSLock()
        private var entries: [Entry] = []

        func record(_ entry: Entry) {
            lock.lock()
            entries.append(entry)
            if entries.count > 64 { entries.removeFirst(entries.count - 64) }
            lock.unlock()
        }

        var all: [Entry] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }

        func reset() {
            lock.lock()
            entries.removeAll()
            lock.unlock()
        }
    }

    /// A background bake of one size that any number of scenes wait for.
    private final class GlassBakeJob: @unchecked Sendable {
        let request: GlassBakeRequest
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: GlassTextures?
        /// Main thread only.
        var completions: [@MainActor (GlassTextures) -> Void] = []
        /// Main thread only: the result reached the cache and the scenes.
        var isDelivered = false

        init(request: GlassBakeRequest) {
            self.request = request
        }

        func finish(_ textures: GlassTextures) {
            lock.lock()
            result = textures
            lock.unlock()
            done.signal()
        }

        /// Blocks until `finish` (at once when it already ran).
        func waitForResult() -> GlassTextures {
            done.wait()
            done.signal()
            lock.lock()
            defer { lock.unlock() }
            return result!
        }
    }

    /// Baked glass of the latest `glassCacheLimit` sizes, newest first. A
    /// size is ~14 MB of textures at 3× (measured on the iPhone 12 mini), so
    /// only the sizes in use stay: Home's jar and one other (a preview).
    static let glassCacheLimit = 2
    private static var glassCache: [(key: GlassTextureKey, textures: GlassTextures)] = []
    private static var glassBakesInFlight: [GlassTextureKey: GlassBakeJob] = [:]
    nonisolated static let glassBakeLedger = GlassBakeLedger()
    /// The main screen's scale, as `UIGraphicsImageRendererFormat.preferred()`.
    private static let glassRenderScale = UIGraphicsImageRendererFormat.preferred().scale
    /// Plain glass cross-fades to the baked glass this fast (≤150 ms).
    static let glassCrossfadeDuration: TimeInterval = 0.15

    enum GlassPresentation: Equatable {
        /// The untextured stand-in (`glassPlaceholderNode`).
        case placeholder
        /// The baked textures (possibly still cross-fading in).
        case baked
    }

    /// Glass textures bake off the main thread (tests may bake inline).
    var bakesGlassInBackground = true
    private(set) var glassPresentation: GlassPresentation = .placeholder
    /// The size whose textures the glass shows.
    private(set) var shownGlassKey: GlassTextureKey?
    /// Those textures' size in points.
    private var shownGlassSize: CGSize?
    /// The glass the scene's current bottle should show.
    private var wantedGlassRequest: GlassBakeRequest?
    /// The size this scene waits on a background bake for.
    private var awaitedGlassKey: GlassTextureKey?
    /// A bake starts on the next main-queue turn (`startGlassBakeIfNeeded`).
    private var isGlassBakeScheduled = false

    private var glassTextureNodes: [SKNode] { [backGlassNode, glassNode, glassHighlightNode] }

    /// Shows the glass of a bottle `size` (outer) in this scene (launch-perf
    /// (a), device audit 2026-09-29: the glass was drawn twice on the main
    /// thread at launch, once at `init`'s guessed size that was never shown,
    /// 42–72 % of Home's first 570–683 ms on an iPhone 12 mini). A cached
    /// size shows at once. Otherwise plain glass shows, and only a presented
    /// scene (its real size) bakes: once per size, off the main thread; the
    /// textures then cross-fade in. A resize keeps the previous textures,
    /// stretched, until the new ones are in.
    private func refreshGlassTextures(for size: CGSize) {
        let request = GlassBakeRequest(size: size, neckInset: neckInset, scale: Self.glassRenderScale)
        let key = request.key
        wantedGlassRequest = request
        guard shownGlassKey != key else { return }
        if let cached = Self.cachedGlass(for: key) {
            showGlass(cached, key: key, animated: false)
            return
        }
        if shownGlassKey == nil { showGlassPlaceholder() }
        guard view != nil else { return }
        guard bakesGlassInBackground else {
            let textures = Self.bakeGlassTextures(request)
            Self.storeGlass(textures, for: key)
            showGlass(textures, key: key, animated: false)
            return
        }
        // A presentation settles its size within one pass (the SKView's
        // resize, then Home's own): the bake takes the size it ends with.
        guard !isGlassBakeScheduled else { return }
        isGlassBakeScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isGlassBakeScheduled = false
                self.startGlassBakeIfNeeded()
            }
        }
    }

    private func startGlassBakeIfNeeded() {
        guard view != nil,
              let request = wantedGlassRequest,
              shownGlassKey != request.key,
              awaitedGlassKey != request.key
        else { return }
        let key = request.key
        // Another scene may have baked this size meanwhile.
        if let cached = Self.cachedGlass(for: key) {
            showGlass(cached, key: key, animated: true)
            return
        }
        awaitedGlassKey = key
        Self.bakeGlassInBackground(request) { [weak self] textures in
            guard let self, self.awaitedGlassKey == key else { return }
            self.awaitedGlassKey = nil
            guard self.wantedGlassRequest?.key == key else { return }
            self.showGlass(textures, key: key, animated: true)
        }
    }

    private func showGlassPlaceholder() {
        glassTextureNodes.forEach {
            $0.removeAction(forKey: ActionKey.glassCrossfade)
            $0.isHidden = true
        }
        glassPlaceholderNode.removeAction(forKey: ActionKey.glassCrossfade)
        glassPlaceholderNode.alpha = 1
        glassPlaceholderNode.isHidden = false
        glassPresentation = .placeholder
    }

    private func showGlass(_ textures: GlassTextures, key: GlassTextureKey, animated: Bool) {
        backGlassNode.fillTexture = textures.back
        glassNode.fillTexture = textures.front
        Self.arrangeGlassHighlights(textures, on: glassHighlightNode, fade: lightEdgeFade)
        shownGlassSize = textures.size
        fitGlassHighlights()
        shownGlassKey = key
        let fromPlaceholder = glassPresentation == .placeholder
        glassPresentation = .baked
        settleGlassNodes()
        // A resting jar runs no actions: it swaps in its one redrawn frame.
        if fromPlaceholder, animated, view != nil, !isPaused, !isIdlePaused {
            let fade = Self.glassCrossfadeDuration
            glassTextureNodes.forEach {
                $0.alpha = 0
                $0.run(.fadeIn(withDuration: fade), withKey: ActionKey.glassCrossfade)
            }
            glassPlaceholderNode.isHidden = false
            glassPlaceholderNode.run(
                .sequence([.fadeOut(withDuration: fade), .hide(), .fadeIn(withDuration: 0)]),
                withKey: ActionKey.glassCrossfade
            )
            requestRedraw(for: fade + JarScene.redrawHold)
        } else {
            requestRedraw()
        }
#if DEBUG && targetEnvironment(simulator)
        if view != nil { JarFrameProbe.shared?.noteGlassReady() }
#endif
    }

    /// The strips map the shown texture onto the bottle as the whole layer
    /// did: stretched to the bottle's exact (or, while a new size bakes,
    /// new) size.
    private func fitGlassHighlights() {
        guard let textureSize = shownGlassSize, textureSize.width > 0, textureSize.height > 0 else { return }
        let outer = outerJarRect.size
        glassHighlightNode.xScale = outer.width / textureSize.width
        glassHighlightNode.yScale = outer.height / textureSize.height
    }

    /// The highlight strips follow their node's blend mode (a capture draws
    /// them as ordinary alpha).
    private func applyGlassHighlightBlendMode() {
        for case let strip as SKSpriteNode in glassHighlightNode.children {
            strip.blendMode = glassHighlightNode.blendMode
        }
    }

    /// The baked glass at full strength and the placeholder gone.
    private func settleGlassNodes() {
        glassTextureNodes.forEach {
            $0.removeAction(forKey: ActionKey.glassCrossfade)
            $0.alpha = 1
            $0.isHidden = false
        }
        glassPlaceholderNode.removeAction(forKey: ActionKey.glassCrossfade)
        glassPlaceholderNode.alpha = 1
        glassPlaceholderNode.isHidden = true
    }

    /// Ends a cross-fade in progress (a resting jar or a capture must never
    /// keep a half-faded bottle).
    private func finishGlassCrossfade() {
        guard glassPresentation == .baked,
              glassPlaceholderNode.action(forKey: ActionKey.glassCrossfade) != nil
                || glassTextureNodes.contains(where: { $0.action(forKey: ActionKey.glassCrossfade) != nil })
        else { return }
        settleGlassNodes()
    }

    /// A capture shows the final glass. A bake still out (only in the first
    /// moments after Home appears) is waited for here.
    func settleGlassForCapture() {
        startGlassBakeIfNeeded()
        if let key = awaitedGlassKey {
            Self.waitForGlassBake(key)
        }
        finishGlassCrossfade()
    }

    private static func cachedGlass(for key: GlassTextureKey) -> GlassTextures? {
        guard let index = glassCache.firstIndex(where: { $0.key == key }) else { return nil }
        let entry = glassCache.remove(at: index)
        glassCache.insert(entry, at: 0)
        return entry.textures
    }

    private static func storeGlass(_ textures: GlassTextures, for key: GlassTextureKey) {
        glassCache.removeAll { $0.key == key }
        glassCache.insert((key, textures), at: 0)
        if glassCache.count > glassCacheLimit {
            glassCache.removeLast(glassCache.count - glassCacheLimit)
        }
    }

    /// One background bake per size, whoever asks for it.
    private static func bakeGlassInBackground(
        _ request: GlassBakeRequest,
        completion: @escaping @MainActor (GlassTextures) -> Void
    ) {
        if let job = glassBakesInFlight[request.key] {
            job.completions.append(completion)
            return
        }
        let job = GlassBakeJob(request: request)
        job.completions.append(completion)
        glassBakesInFlight[request.key] = job
        DispatchQueue.global(qos: .userInitiated).async {
            job.finish(JarScene.bakeGlassTextures(request))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    JarScene.deliverGlassBake(job)
                }
            }
        }
    }

    /// Caches a finished bake and hands it to the scenes waiting for it.
    private static func deliverGlassBake(_ job: GlassBakeJob) {
        guard !job.isDelivered else { return }
        job.isDelivered = true
        let textures = job.waitForResult()
        if glassBakesInFlight[job.request.key] === job {
            glassBakesInFlight[job.request.key] = nil
        }
        storeGlass(textures, for: job.request.key)
        let completions = job.completions
        job.completions.removeAll()
        completions.forEach { $0(textures) }
    }

    private static func waitForGlassBake(_ key: GlassTextureKey) {
        guard let job = glassBakesInFlight[key] else { return }
        deliverGlassBake(job)
    }

#if DEBUG
    /// Forgets every baked glass size (tests start from a cold launch).
    static func resetGlassCacheForTesting() {
        glassCache.removeAll()
        glassBakesInFlight.removeAll()
        glassBakeLedger.reset()
    }

    static var cachedGlassKeysForTesting: [GlassTextureKey] { glassCache.map(\.key) }
#endif

    /// Glass v2 (Docs/GemExperienceDesign.md §7.8), pre-rendered once per jar
    /// size. Back: absorption tint and inner shadows. Front: 7 pt wall band,
    /// warm left rim, cool right rim with a lower-right flare, a 14 pt base
    /// lens with its caustic line, neck ridges and a faint outline.
    /// Highlights (additive, moved ±6 pt with tilt): two vertical reflection
    /// bands and the shoulder light. No SKEffectNode or CIFilter. Safe off
    /// the main thread (launch-perf (a)); it touches no scene state.
    nonisolated static func bakeGlassTextures(_ request: GlassBakeRequest) -> GlassTextures {
        let width = CGFloat(request.key.width)
        let height = CGFloat(request.key.height)
        let neckInset = request.neckInset
        glassBakeLedger.record(GlassBakeLedger.Entry(key: request.key, onMainThread: Thread.isMainThread))
#if DEBUG && targetEnvironment(simulator)
        let bakeStart = CACurrentMediaTime()
        defer {
            let line = String(
                format: "glass-bake size=%.0fx%.0f ms=%.1f main=%d",
                width, height, (CACurrentMediaTime() - bakeStart) * 1_000, Thread.isMainThread ? 1 : 0
            )
            DispatchQueue.main.async {
                MainActor.assumeIsolated { JarFrameProbe.shared?.note(line) }
            }
        }
#endif
        let renderSize = CGSize(width: width, height: height)
        // Jar path in y-down texture space.
        var flip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        let outline = jarPath(
            in: CGRect(origin: .zero, size: renderSize),
            neckInset: neckInset
        ).copy(using: &flip) ?? CGPath(rect: CGRect(origin: .zero, size: renderSize), transform: nil)
        let space = CGColorSpaceCreateDeviceRGB()
        let format = UIGraphicsImageRendererFormat()
        format.scale = request.key.scale
        format.opaque = false
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: renderSize, format: format)
        let warm = JarPalette.color(hex: Constants.Color.auroraWarm)
        let peach = JarPalette.color(hex: "#FFB38A")
        let cool = JarPalette.color(hex: Constants.Color.auroraCool)
        let blue = JarPalette.color(hex: Constants.Color.floorGlow)
        let shoulderY = min(52, height * 0.13)
        let neckHeight = min(16, height * 0.04)

        /// Soft inner glow along the silhouette: widening strokes clipped to
        /// the interior, masked to one side by a horizontal gradient.
        func innerRim(
            _ context: CGContext,
            colors: [UIColor],
            alpha: CGFloat,
            depth: CGFloat,
            fromLeft: Bool
        ) {
            context.saveGState()
            context.addPath(outline)
            context.clip()
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            let passes = 6
            for pass in 0 ..< passes {
                let t = CGFloat(pass) / CGFloat(passes - 1)
                let color = colors[min(colors.count - 1, Int(t * CGFloat(colors.count - 1) + 0.5))]
                context.setStrokeColor(color.withAlphaComponent(alpha * pow(1 - t, 1.6) * 0.55).cgColor)
                context.setLineWidth(max(1, depth * 2 * (0.12 + t)))
                context.addPath(outline)
                context.strokePath()
            }
            // Side mask.
            context.setBlendMode(.destinationIn)
            let mask = [
                UIColor(white: 1, alpha: 1).cgColor,
                UIColor(white: 1, alpha: 0.35).cgColor,
                UIColor(white: 1, alpha: 0).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: mask, locations: [0, 0.30, 0.56]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: fromLeft ? 0 : width, y: 0),
                    end: CGPoint(x: fromLeft ? width : 0, y: 0),
                    options: []
                )
            }
            context.endTransparencyLayer()
            context.restoreGState()
        }

        let back = renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.addPath(outline)
            context.clip()
            // Absorption follows the path length through the back wall:
            // clear in the middle (where the time core glows through), deeper
            // toward the side walls.
            let absorption = JarPalette.color(hex: Constants.Color.glassAbsorption)
            let wall = [
                absorption.withAlphaComponent(0.20).cgColor,
                absorption.withAlphaComponent(0.10).cgColor,
                absorption.withAlphaComponent(0.06).cgColor,
                absorption.withAlphaComponent(0.10).cgColor,
                absorption.withAlphaComponent(0.20).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: wall, locations: [0, 0.28, 0.5, 0.72, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: height / 2),
                    end: CGPoint(x: width, y: height / 2),
                    options: []
                )
            }
            // Inner shadow in the lower back corners and under the shoulders.
            for center in [
                CGPoint(x: 0, y: height), CGPoint(x: width, y: height),
                CGPoint(x: width * 0.08, y: shoulderY + 10), CGPoint(x: width * 0.92, y: shoulderY + 10)
            ] {
                let shade = [
                    UIColor(red: 0.01, green: 0.02, blue: 0.06, alpha: 0.18).cgColor,
                    UIColor(red: 0.01, green: 0.02, blue: 0.06, alpha: 0).cgColor
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: space, colors: shade, locations: [0, 1]) {
                    context.drawRadialGradient(
                        gradient,
                        startCenter: center, startRadius: 0,
                        endCenter: center, endRadius: width * 0.22,
                        options: []
                    )
                }
            }
            // Faint back wall contour seen through the front.
            context.setStrokeColor(JarPalette.color(hex: Constants.Color.auroraViolet).withAlphaComponent(0.16).cgColor)
            context.setLineWidth(2)
            context.addPath(outline)
            context.strokePath()
        }

        let front = renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.saveGState()
            context.addPath(outline)
            context.clip()
            // Very light body tint: a hint of warm left, cool right.
            let body = [
                warm.withAlphaComponent(0.05).cgColor,
                UIColor.clear.cgColor,
                cool.withAlphaComponent(0.05).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: body, locations: [0, 0.5, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: height / 2),
                    end: CGPoint(x: width, y: height / 2),
                    options: []
                )
            }
            // Wall thickness: a 7 pt cool band inside the silhouette.
            context.setStrokeColor(cool.withAlphaComponent(0.18).cgColor)
            context.setLineWidth(14)
            context.addPath(outline)
            context.strokePath()
            context.setStrokeColor(UIColor.white.withAlphaComponent(0.10).cgColor)
            context.setLineWidth(15.5)
            context.addPath(outline)
            context.replacePathWithStrokedPath()
            context.setLineWidth(0.8)
            context.strokePath()

            // Base lens: 14 pt thick, a dark refraction band over a bright
            // caustic line at the floor the gems rest on.
            let lensTop = height - 14
            let refraction = [
                UIColor(red: 0.04, green: 0.06, blue: 0.16, alpha: 0).cgColor,
                UIColor(red: 0.04, green: 0.06, blue: 0.16, alpha: 0.12).cgColor,
                UIColor(red: 0.30, green: 0.40, blue: 0.62, alpha: 0.14).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: refraction, locations: [0, 0.35, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: lensTop - 6),
                    end: CGPoint(x: 0, y: height),
                    options: []
                )
            }
            let caustic = [
                UIColor.clear.cgColor,
                warm.withAlphaComponent(0.75).cgColor,
                UIColor.white.withAlphaComponent(0.85).cgColor,
                cool.withAlphaComponent(0.75).cgColor,
                UIColor.clear.cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: space,
                colors: caustic,
                locations: [0.04, 0.26, 0.5, 0.74, 0.96]
            ) {
                for (y, thickness, alpha) in [(height - 10, CGFloat(2), CGFloat(1)), (height - 2.5, CGFloat(1.2), CGFloat(0.7))] {
                    context.saveGState()
                    context.setAlpha(alpha)
                    context.clip(to: CGRect(x: 0, y: y - thickness / 2, width: width, height: thickness))
                    context.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: 0, y: y),
                        end: CGPoint(x: width, y: y),
                        options: []
                    )
                    context.restoreGState()
                }
            }

            // Neck ridges just under the collar: two thin lit lines.
            for offset in [CGFloat(3), 7] {
                let y = neckHeight + offset
                let ridge = CGMutablePath()
                ridge.move(to: CGPoint(x: neckInset - 4, y: y))
                ridge.addQuadCurve(
                    to: CGPoint(x: width - neckInset + 4, y: y),
                    control: CGPoint(x: width / 2, y: y + 3)
                )
                context.setStrokeColor(UIColor.white.withAlphaComponent(offset < 5 ? 0.22 : 0.12).cgColor)
                context.setLineWidth(0.8)
                context.addPath(ridge)
                context.strokePath()
            }
            context.restoreGState()

            // Warm left rim (coral → peach) and cool right rim (cyan → blue):
            // thick glass that glows from within.
            innerRim(context, colors: [warm, peach], alpha: 1, depth: 15, fromLeft: true)
            innerRim(context, colors: [cool, blue], alpha: 0.95, depth: 15, fromLeft: false)

            // Wall specular lines (round 12): down each wall, from the
            // shoulder to 75 % of the height, fading at both ends, a 1.5 pt
            // white core (α0.95) in a 5 pt glow (α0.25).
            context.saveGState()
            for (x, alpha) in [(CGFloat(5.5), CGFloat(0.95)), (width - 5.5, CGFloat(0.95))] {
                let top = shoulderY + 8
                let bottom = height * 0.75
                for (lineWidth, lineAlpha) in [(CGFloat(5), CGFloat(0.25)), (CGFloat(1.5), alpha)] {
                    context.saveGState()
                    context.clip(to: CGRect(x: x - lineWidth / 2, y: top, width: lineWidth, height: bottom - top))
                    let line = [
                        UIColor.white.withAlphaComponent(0).cgColor,
                        UIColor.white.withAlphaComponent(lineAlpha).cgColor,
                        UIColor.white.withAlphaComponent(lineAlpha * 0.85).cgColor,
                        UIColor.white.withAlphaComponent(0).cgColor
                    ] as CFArray
                    if let gradient = CGGradient(colorsSpace: space, colors: line, locations: [0, 0.16, 0.72, 1]) {
                        context.drawLinearGradient(
                            gradient,
                            start: CGPoint(x: x, y: top),
                            end: CGPoint(x: x, y: bottom),
                            options: []
                        )
                    }
                    context.restoreGState()
                }
            }
            context.restoreGState()

            // Lower-right flare streak in the cool rim.
            context.saveGState()
            context.addPath(outline)
            context.clip()
            let flare = [
                UIColor.white.withAlphaComponent(0.55).cgColor,
                cool.withAlphaComponent(0.22).cgColor,
                UIColor.clear.cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: flare, locations: [0, 0.35, 1]) {
                context.translateBy(x: width - 4, y: height * 0.80)
                context.scaleBy(x: 0.10, y: 1)
                context.drawRadialGradient(
                    gradient,
                    startCenter: .zero, startRadius: 0,
                    endCenter: .zero, endRadius: height * 0.16,
                    options: []
                )
            }
            context.restoreGState()

            // Faint outline so the silhouette stays legible on Dawn.
            context.setStrokeColor(JarPalette.color(hex: Constants.Color.glassEdge).withAlphaComponent(0.32).cgColor)
            context.setLineWidth(1)
            context.addPath(outline)
            context.strokePath()
        }

        let highlights = renderer.image { rendererContext in
            let context = rendererContext.cgContext
            context.addPath(outline)
            context.clip()
            // Two soft vertical reflection bands (0.2 and 0.75 of the width).
            for (center, bandWidth) in [(width * 0.20, width * 0.05), (width * 0.75, width * 0.03)] {
                let band = [
                    UIColor.white.withAlphaComponent(0.12).cgColor,
                    UIColor.white.withAlphaComponent(0.06).cgColor,
                    UIColor.clear.cgColor
                ] as CFArray
                guard let gradient = CGGradient(colorsSpace: space, colors: band, locations: [0, 0.6, 1]) else { continue }
                context.saveGState()
                context.translateBy(x: center, y: height * 0.52)
                context.scaleBy(x: 1, y: height * 0.36 / max(bandWidth, 1))
                context.drawRadialGradient(
                    gradient,
                    startCenter: .zero, startRadius: 0,
                    endCenter: .zero, endRadius: bandWidth,
                    options: []
                )
                context.restoreGState()
            }
            // Specular streaks on the glass (round 12): the window light
            // seen in the front wall, 18 % in from the left and 10 % in
            // from the right, from the shoulder to 75 % of the height: a
            // 2 pt white core (α0.85) in an 8 pt glow (α0.3), tapered at
            // both ends. Additive, so they ride the tilt with the bands.
            for (center, alpha) in [(width * 0.18, CGFloat(0.85)), (width * 0.90, CGFloat(0.8))] {
                let top = shoulderY + 12
                let bottom = height * 0.75
                for (lineWidth, lineAlpha) in [(CGFloat(8), CGFloat(0.3)), (CGFloat(2), alpha)] {
                    context.saveGState()
                    context.clip(to: CGRect(x: center - lineWidth / 2, y: top, width: lineWidth, height: bottom - top))
                    let streak = [
                        UIColor.white.withAlphaComponent(0).cgColor,
                        UIColor.white.withAlphaComponent(lineAlpha).cgColor,
                        UIColor.white.withAlphaComponent(lineAlpha * 0.7).cgColor,
                        UIColor.white.withAlphaComponent(0).cgColor
                    ] as CFArray
                    if let gradient = CGGradient(colorsSpace: space, colors: streak, locations: [0, 0.2, 0.62, 1]) {
                        context.drawLinearGradient(
                            gradient,
                            start: CGPoint(x: center, y: top),
                            end: CGPoint(x: center, y: bottom),
                            options: []
                        )
                    }
                    context.restoreGState()
                }
            }
            // Shoulder light on the right shoulder, a warmer one left, each
            // with a white specular core along the curve (round 12).
            for (fromLeft, color, alpha) in [(false, GemColor(cool).mixed(with: .white, amount: 0.7).withAlpha(1), CGFloat(0.9)), (true, GemColor(peach).mixed(with: .white, amount: 0.55).withAlpha(1), CGFloat(0.72))] {
                let x0 = fromLeft ? neckInset * 0.55 : width - neckInset * 0.55
                let arc = CGMutablePath()
                arc.move(to: CGPoint(x: fromLeft ? neckInset - 2 : width - neckInset + 2, y: neckHeight + 4))
                arc.addQuadCurve(
                    to: CGPoint(x: fromLeft ? 6 : width - 6, y: shoulderY + 6),
                    control: CGPoint(x: x0, y: neckHeight + 6)
                )
                context.setLineCap(.round)
                for pass in 0 ..< 3 {
                    context.setStrokeColor(color.withAlphaComponent(alpha * [0.22, 0.4, 1][pass]).cgColor)
                    context.setLineWidth([7, 4, 1.6][pass])
                    context.addPath(arc)
                    context.strokePath()
                }
            }
        }

        let textures = [back, front, highlights].map { image -> SKTexture in
            let texture = SKTexture(image: image)
            texture.filteringMode = .linear
            return texture
        }
        return GlassTextures(
            back: textures[0],
            front: textures[1],
            highlights: textures[2],
            size: renderSize,
            highlightRegions: highlights.cgImage.map { litRegions(of: $0, scale: request.key.scale) }
                ?? [CGRect(origin: .zero, size: renderSize)]
        )
    }

    /// launch-perf (c): the parts of `image` that hold any light, as
    /// rectangles in points (y up, from its bottom-left) on a `tile`-point
    /// grid. A tile counts when a pixel within 2 px of it is lit (linear
    /// filtering reads one texel over), and rectangles that would overlap
    /// or touch are merged, so no pixel is drawn twice or lies on a seam.
    /// The glass highlights are ~38 % of the bottle's rectangle this way.
    nonisolated static func litRegions(of image: CGImage, scale: CGFloat, tile tilePoints: CGFloat = 12) -> [CGRect] {
        let width = image.width
        let height = image.height
        let whole = [CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: CGFloat(height) / scale)]
        guard width > 0, height > 0, scale > 0 else { return whole }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: buffer.baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  )
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return whole }
        // Tiles in pixels; row 0 is the image's top.
        let tile = max(1, Int((tilePoints * scale).rounded()))
        let columns = (width + tile - 1) / tile
        let rows = (height + tile - 1) / tile
        var lit = [Bool](repeating: false, count: columns * rows)
        let margin = 2
        for y in 0 ..< height {
            let rowStart = y * width * 4
            for x in 0 ..< width where bytes[rowStart + x * 4 + 3] != 0 {
                let c0 = max(0, x - margin) / tile
                let c1 = min(width - 1, x + margin) / tile
                let r0 = max(0, y - margin) / tile
                let r1 = min(height - 1, y + margin) / tile
                for r in r0 ... r1 {
                    for c in c0 ... c1 { lit[r * columns + c] = true }
                }
            }
        }
        // Connected groups of lit tiles, as bounding boxes (inclusive).
        typealias Box = (c0: Int, r0: Int, c1: Int, r1: Int)
        var boxes: [Box] = []
        var seen = [Bool](repeating: false, count: lit.count)
        for start in lit.indices where lit[start] && !seen[start] {
            seen[start] = true
            var stack = [start]
            var box: Box = (start % columns, start / columns, start % columns, start / columns)
            while let index = stack.popLast() {
                let c = index % columns
                let r = index / columns
                box = (min(box.c0, c), min(box.r0, r), max(box.c1, c), max(box.r1, r))
                for (dc, dr) in [(1, 0), (-1, 0), (0, 1), (0, -1)] {
                    let nc = c + dc
                    let nr = r + dr
                    guard nc >= 0, nc < columns, nr >= 0, nr < rows else { continue }
                    let neighbour = nr * columns + nc
                    if lit[neighbour], !seen[neighbour] {
                        seen[neighbour] = true
                        stack.append(neighbour)
                    }
                }
            }
            boxes.append(box)
        }
        // Boxes that overlap or touch (an edge or a corner) become one.
        var merging = true
        while merging {
            merging = false
            search: for i in boxes.indices {
                for j in boxes.indices where j > i {
                    let a = boxes[i]
                    let b = boxes[j]
                    guard a.c0 <= b.c1 + 1, b.c0 <= a.c1 + 1, a.r0 <= b.r1 + 1, b.r0 <= a.r1 + 1 else { continue }
                    boxes[i] = (min(a.c0, b.c0), min(a.r0, b.r0), max(a.c1, b.c1), max(a.r1, b.r1))
                    boxes.remove(at: j)
                    merging = true
                    break search
                }
            }
        }
        return boxes.map { box in
            let x0 = box.c0 * tile
            let y0 = box.r0 * tile
            let x1 = min(width, (box.c1 + 1) * tile)
            let y1 = min(height, (box.r1 + 1) * tile)
            return CGRect(
                x: CGFloat(x0) / scale,
                y: CGFloat(height - y1) / scale,
                width: CGFloat(x1 - x0) / scale,
                height: CGFloat(y1 - y0) / scale
            )
        }
    }

    /// launch-perf (c): the moving highlights as strips of their one baked
    /// texture, one per lit region (largest first), placed from the
    /// texture's centre. They share the texture, the shader and the blend
    /// mode, so SpriteKit draws them in one batch, and they draw the same
    /// pixels as the whole layer
    /// (`testGlassHighlightStripsDrawTheWholeLayersPixels`).
    /// Shows the highlights on `node` as strips: the node draws the first
    /// (its anchor keeps its origin at the bottle's centre, where the tilt
    /// moves it) and holds the others as children with its blend mode and
    /// the edge fade.
    static func arrangeGlassHighlights(_ textures: GlassTextures, on node: SKSpriteNode, fade: JarLightEdgeFade?) {
        node.removeAllChildren()
        var strips = glassHighlightStrips(textures)
        guard !strips.isEmpty else {
            node.texture = nil
            node.size = .zero
            return
        }
        let first = strips.removeFirst()
        node.texture = first.texture
        node.size = first.size
        node.anchorPoint = CGPoint(
            x: 0.5 - first.position.x / max(first.size.width, 1),
            y: 0.5 - first.position.y / max(first.size.height, 1)
        )
        for strip in strips {
            strip.blendMode = node.blendMode
            fade?.apply(to: strip)
            node.addChild(strip)
        }
    }

    static func glassHighlightStrips(_ textures: GlassTextures) -> [SKSpriteNode] {
        let size = textures.size
        let regions = textures.highlightRegions.sorted { $0.width * $0.height > $1.width * $1.height }
        return regions.map { region in
            let texture = SKTexture(
                rect: CGRect(
                    x: region.minX / size.width,
                    y: region.minY / size.height,
                    width: region.width / size.width,
                    height: region.height / size.height
                ),
                in: textures.highlights
            )
            texture.filteringMode = .linear
            let strip = SKSpriteNode(texture: texture, size: region.size)
            strip.name = "jar.glass.highlights.strip"
            strip.position = CGPoint(x: region.midX - size.width / 2, y: region.midY - size.height / 2)
            return strip
        }
    }

    // MARK: Copper collar

    private static let collarTextureCache = NSCache<NSString, SKTexture>()

    /// Rose-gold band around the neck: base #B8735A, highlight #F2C4A8,
    /// shade #5A2E22 (engravings only), two white specular bands, vertical
    /// anisotropic highlight bands whose position follows the tilt state,
    /// and up to six engraved milestone marks on the lower edge. The mouth
    /// stays open.
    private static func collarTexture(width: CGFloat, tilt: Int, marks: Int) -> SKTexture {
        let key = NSString(string: "\(Int(width.rounded()))-\(tilt)-\(marks)")
        if let cached = collarTextureCache.object(forKey: key) { return cached }
        let height: CGFloat = 14
        let size = CGSize(width: width, height: height + 3)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        format.preferredRange = .standard
        let base = JarPalette.color(hex: "#B8735A")
        let highlight = JarPalette.color(hex: "#F2C4A8")
        let shade = JarPalette.color(hex: "#5A2E22")
        let image = UIGraphicsImageRenderer(size: size, format: format).image { rendererContext in
            let context = rendererContext.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            // Cylinder band: both edges bow toward the viewer.
            let band = CGMutablePath()
            band.move(to: CGPoint(x: 0, y: 1.5))
            band.addQuadCurve(to: CGPoint(x: width, y: 1.5), control: CGPoint(x: width / 2, y: 3.2))
            band.addLine(to: CGPoint(x: width, y: height - 1))
            band.addQuadCurve(to: CGPoint(x: 0, y: height - 1), control: CGPoint(x: width / 2, y: height + 2.4))
            band.closeSubpath()
            context.saveGState()
            context.addPath(band)
            context.clip()
            // Polished rose gold (round 12): pale lip #FFE3CF, #D9967A
            // body, a slightly deeper waist, and the lower edge lit again
            // (#D9967A → #FFE3CF) instead of a brown band.
            let vertical = [
                JarPalette.color(hex: "#FFE3CF").cgColor,
                JarPalette.color(hex: "#D9967A").cgColor,
                JarPalette.color(hex: "#C98468").cgColor,
                JarPalette.color(hex: "#D9967A").cgColor,
                JarPalette.color(hex: "#FFE3CF").cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: vertical, locations: [0, 0.30, 0.52, 0.78, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: 0, y: height + 2),
                    options: []
                )
            }
            // White specular bands: at 30 % of the height (under the mouth's
            // rim on screen) and a second one at 62 %, below the rim where
            // it shows; each a 2 pt white core (α0.95) with soft edges.
            let bandColors = [
                UIColor.white.withAlphaComponent(0).cgColor,
                UIColor.white.withAlphaComponent(0.95).cgColor,
                UIColor.white.withAlphaComponent(0.95).cgColor,
                UIColor.white.withAlphaComponent(0).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: bandColors, locations: [0, 0.3, 0.7, 1]) {
                for bandY in [height * 0.30, height * 0.62] {
                    context.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: 0, y: bandY - 1.7),
                        end: CGPoint(x: 0, y: bandY + 1.7),
                        options: []
                    )
                }
            }
            // Horizontal shading: the band turns away at both ends (a
            // rose shade, never brown).
            let ends = [
                base.withAlphaComponent(0.55).cgColor,
                UIColor.clear.cgColor,
                UIColor.clear.cgColor,
                base.withAlphaComponent(0.65).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: ends, locations: [0, 0.16, 0.84, 1]) {
                context.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: width, y: 0),
                    options: []
                )
            }
            // Anisotropic highlight streaks; tilt slides them.
            let shift = CGFloat(tilt) * 0.07
            for (center, streakWidth, alpha) in [
                (0.20 + shift, 0.07, CGFloat(0.95)),
                (0.34 + shift, 0.025, CGFloat(0.6)),
                (0.80 + shift, 0.05, CGFloat(0.75))
            ] {
                let streak = [
                    UIColor.clear.cgColor,
                    GemColor(highlight).mixed(with: .white, amount: 0.5).withAlpha(alpha).cgColor,
                    UIColor.clear.cgColor
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: space, colors: streak, locations: [0, 0.5, 1]) {
                    context.drawLinearGradient(
                        gradient,
                        start: CGPoint(x: width * (center - streakWidth), y: 0),
                        end: CGPoint(x: width * (center + streakWidth), y: 0),
                        options: []
                    )
                }
            }
            // Engraved milestone marks on the lower edge.
            if marks > 0 {
                let spacing: CGFloat = 5
                let start = width / 2 - spacing * CGFloat(marks - 1) / 2
                for index in 0 ..< marks {
                    let x = start + spacing * CGFloat(index)
                    context.setStrokeColor(shade.withAlphaComponent(0.95).cgColor)
                    context.setLineWidth(1)
                    context.move(to: CGPoint(x: x, y: height - 5.5))
                    context.addLine(to: CGPoint(x: x, y: height - 1.5))
                    context.strokePath()
                    context.setStrokeColor(highlight.withAlphaComponent(0.8).cgColor)
                    context.setLineWidth(0.5)
                    context.move(to: CGPoint(x: x + 0.8, y: height - 5.5))
                    context.addLine(to: CGPoint(x: x + 0.8, y: height - 1.5))
                    context.strokePath()
                }
            }
            context.restoreGState()
            // Bright lip and dark lower edge.
            context.setStrokeColor(GemColor(highlight).mixed(with: .white, amount: 0.4).withAlpha(0.9).cgColor)
            context.setLineWidth(0.8)
            context.move(to: CGPoint(x: 1.5, y: 1.9))
            context.addQuadCurve(to: CGPoint(x: width - 1.5, y: 1.9), control: CGPoint(x: width / 2, y: 3.6))
            context.strokePath()
            context.setStrokeColor(base.withAlphaComponent(0.7).cgColor)
            context.move(to: CGPoint(x: 1.5, y: height - 1))
            context.addQuadCurve(to: CGPoint(x: width - 1.5, y: height - 1), control: CGPoint(x: width / 2, y: height + 2.2))
            context.strokePath()
        }
        let texture = SKTexture(image: image)
        texture.filteringMode = .linear
        collarTextureCache.setObject(texture, forKey: key)
        return texture
    }

    private func rebuildCollar() {
        guard size.width > .zero, size.height > .zero else { return }
        requestRedraw()
        let outer = outerJarRect
        let mouthWidth = outer.width - neckInset * 2
        let width = mouthWidth + 8
        let height: CGFloat = 17
        collarNode.position = CGPoint(x: outer.midX, y: outer.maxY - 9.5)
        collarNode.zPosition = JarZPosition.glass + 1.1
        for (node, tilt) in [(collarLeftNode, -1), (collarCenterNode, 0), (collarRightNode, 1)] {
            node.texture = Self.collarTexture(width: width, tilt: tilt, marks: milestoneTraceCount)
            node.size = CGSize(width: width, height: height)
            // Two states cross-fade: keep their former child order explicit
            // now that the view ignores sibling order.
            node.zPosition = CGFloat(tilt + 1) * 0.01
        }
        updateCollarTilt(opticalTiltFraction)
    }

    private func rebuildLid() {
        let width = max(1, outerJarRect.width - neckInset * 2 - 4)
        let face = CGRect(x: -width / 2, y: -7, width: width, height: 14)
        // Home's bottle fills its viewport. Keep the whole pane and grip
        // inside the top edge, seated over the containment boundary.
        lidNode.position = CGPoint(x: outerJarRect.midX, y: outerJarRect.maxY - 8)
        lidNode.zPosition = JarZPosition.glass + 1.6

        lidFaceNode.path = CGPath(ellipseIn: face, transform: nil)
        lidFaceNode.fillColor = JarPalette.color(hex: "#BED8EE").withAlphaComponent(0.30)
        lidFaceNode.strokeColor = JarPalette.specular.withAlphaComponent(0.76)
        lidFaceNode.lineWidth = 1.3
        lidFaceNode.glowWidth = 0
        lidFaceNode.zPosition = 0

        // A lower lip shows the pane's thickness instead of an empty hole.
        let edge = CGMutablePath()
        edge.move(to: CGPoint(x: -width / 2, y: -1))
        edge.addQuadCurve(to: CGPoint(x: width / 2, y: -1), control: CGPoint(x: 0, y: -13))
        lidEdgeNode.path = edge
        lidEdgeNode.fillColor = .clear
        lidEdgeNode.strokeColor = JarPalette.warmSpecular.withAlphaComponent(0.80)
        lidEdgeNode.lineWidth = 2.1
        lidEdgeNode.glowWidth = 0
        lidEdgeNode.zPosition = 0.1

        // The reflection crosses the whole sealed face, not just its rim.
        let reflection = CGMutablePath()
        reflection.move(to: CGPoint(x: -width * 0.34, y: 0))
        reflection.addQuadCurve(to: CGPoint(x: width * 0.28, y: 3), control: CGPoint(x: -width * 0.06, y: 6))
        lidReflectionNode.path = reflection
        lidReflectionNode.fillColor = .clear
        lidReflectionNode.strokeColor = JarPalette.specular.withAlphaComponent(0.70)
        lidReflectionNode.lineWidth = 1.8
        lidReflectionNode.glowWidth = 0
        lidReflectionNode.zPosition = 0.2

        lidGripNode.path = CGPath(roundedRect: CGRect(x: -9, y: 3, width: 18, height: 4), cornerWidth: 2, cornerHeight: 2, transform: nil)
        lidGripNode.fillColor = JarPalette.warmSpecular.withAlphaComponent(0.82)
        lidGripNode.strokeColor = JarPalette.specular.withAlphaComponent(0.84)
        lidGripNode.lineWidth = 0.6
        lidGripNode.glowWidth = 0
        lidGripNode.zPosition = 0.3
        refreshLidPresentation(animated: false)
    }

    private func refreshLidPresentation(animated: Bool = true) {
        let opensForEntry = enteringPhases.values.contains(where: \.isInTheNeck)
        guard opensForEntry != lidIsOpen || !animated else { return }
        lidIsOpen = opensForEntry
        lidNode.removeAction(forKey: "jar.lid.entry")
        let alpha: CGFloat = opensForEntry ? 0 : 1
        guard animated, !reduceMotion, !isPaused else {
            lidNode.alpha = alpha
            return
        }
        lidNode.run(.fadeAlpha(to: alpha, duration: opensForEntry ? 0.10 : 0.18), withKey: "jar.lid.entry")
    }

    /// Crossfades the three pre-rendered collar states; never more than two
    /// are drawn.
    private func updateCollarTilt(_ fraction: CGFloat) {
        let amount = min(abs(fraction), 1)
        collarCenterNode.alpha = 1 - amount
        collarLeftNode.alpha = fraction < 0 ? amount : 0
        collarRightNode.alpha = fraction > 0 ? amount : 0
        for node in [collarCenterNode, collarLeftNode, collarRightNode] {
            node.isHidden = node.alpha <= 0.001
        }
    }

    private func addStaticEdge(
        from start: CGPoint,
        to end: CGPoint,
        category: UInt32,
        parent: SKNode
    ) {
        let node = SKNode()
        let body = SKPhysicsBody(edgeFrom: start, to: end)
        body.friction = Constants.Jar.friction
        body.restitution = Constants.Jar.restitution
        body.categoryBitMask = category
        body.collisionBitMask = JarPhysicsCategory.pebble
        body.contactTestBitMask = JarPhysicsCategory.pebble
        node.physicsBody = body
        parent.addChild(node)
    }

    private func rebuildFloor() {
        floorNode.removeAllChildren()
        addStaticEdge(
            from: CGPoint(x: interiorRect.minX, y: currentFloorY),
            to: CGPoint(x: interiorRect.maxX, y: currentFloorY),
            category: JarPhysicsCategory.floor,
            parent: floorNode
        )
    }

    private func renderBaseLayers(animatedStratumID: UUID? = nil) {
        requestRedraw()
        let previousScale = strataRenderer.compactionScale
        strataRenderer.render(
            strata: visualStrata,
            bedrock: bedrock,
            in: interiorRect,
            showsMonthLabels: showsMonthLabels,
            animatedStratumID: animatedStratumID,
            reduceMotion: reduceMotion
        )
        if previousScale >= 1, strataRenderer.compactionScale < 1 {
            onCapacityEvent?(
                .layersCompacted(
                    layerCount: visualStrata.count,
                    scale: strataRenderer.compactionScale
                )
            )
        }
    }

    @discardableResult
    private func enqueue(
        _ descriptor: PebbleDescriptor,
        delay: TimeInterval,
        origin: DropOrigin = .interior
    ) -> Bool {
        guard acceptedPebbleIDs.insert(descriptor.id).inserted else { return false }
        // jar-03: every queued gem lands with a thud and a haptic. Start both
        // engines now, without blocking, while the gem is still falling,
        // instead of cold-starting them inside the landing's contact callback.
        soundSynth.prewarm()
        haptics.prewarm()
        dropQueue.append(
            QueuedDrop(
                descriptor: descriptor,
                horizontalUnit: origin == .sceneTop ? 0 : interiorDropHorizontalUnit(),
                origin: origin,
                readyUptime: interactionClock() + delay,
                needsSpecialAnticipation: shouldShowSpecialAnticipation(for: descriptor)
            )
        )
        resumeSimulation()
        if !descriptor.isScreenTimeObstacle { reportApproachingCapacity() }
        return true
    }

    private func shouldShowSpecialAnticipation(for descriptor: PebbleDescriptor) -> Bool {
        if descriptor.isAchievement { return true }
        guard rareRewardMode.usesEnhancedPresentation else { return false }
        return presentationKind(for: descriptor) != .normal
    }

    /// Keep retained reward metadata testable without letting a caller that
    /// bypasses Home's projection re-enable the unreleased visual treatment.
    private func presentationKind(for descriptor: PebbleDescriptor) -> PebbleKind {
        RareRewardReleasePolicy.permitsInternalTestOverride(true)
            ? descriptor.kind
            : .normal
    }

    private func readyDropUptime() -> TimeInterval? {
        guard !isBakeInProgress, !dropQueue.isEmpty else { return nil }
        let now = interactionClock()
        guard dropQueue[0].readyUptime <= now,
              now - lastSpawnUptime >= Constants.Jar.dropInterval else { return nil }
        return now
    }

    private func processReadyDrop(at now: TimeInterval, recheckFusion: Bool) {
        // Once the live chamber reaches capacity, preserve the rest of the
        // queue until the last spawned stone has landed and its reward beat is
        // visible. The following update frame can then bake safely.
        if recheckFusion, needsAggregation() {
            _ = beginBakeIfNeeded(force: false)
            return
        }

        if !dropQueue[0].descriptor.isScreenTimeObstacle,
           studyPhysicalBodyCount >= Constants.Jar.maxPhysicsBodies {
            if !beginBakeIfNeeded(force: true) {
                if !hasReportedHardLimit {
                    hasReportedHardLimit = true
                    onCapacityEvent?(
                        .hardLimitReached(
                            physicalCount: physicalPebbleCount,
                            queuedDrops: dropQueue.count
                        )
                    )
                }
            }
            return
        }

        if dropQueue[0].needsSpecialAnticipation {
            dropQueue[0].needsSpecialAnticipation = false
            if !reduceMotion,
               shouldShowSpecialAnticipation(for: dropQueue[0].descriptor) {
                dropQueue[0].readyUptime = now + Constants.Jar.goldPreDropDuration
                showSpecialAnticipation(
                    for: dropQueue[0].descriptor,
                    horizontalUnit: dropQueue[0].horizontalUnit
                )
                return
            }
        }

        let next = dropQueue.removeFirst()
        hasReportedHardLimit = false
        spawn(next.descriptor, horizontalUnit: next.horizontalUnit, origin: next.origin)
        lastSpawnUptime = now
        _ = beginBakeIfNeeded(force: false)
    }

    private func spawn(
        _ descriptor: PebbleDescriptor,
        horizontalUnit: CGFloat,
        origin: DropOrigin
    ) {
        // D4: the incoming gem counts toward the jar's area now and falls at
        // the scale the pile takes when it lands (usually smaller; larger
        // only after the jar itself had to shrink, e.g. under a card).
        let arrivalScale = resolvedJarScale(adding: [descriptor])
        if abs(arrivalScale - jarScale) > 0.0001 {
            scheduledJarScale = arrivalScale
        }
        let node = makePebbleNode(descriptor, studyScale: arrivalScale)
        let xRange = interiorRect.width * Constants.Jar.dropHorizontalRangeFraction
        // F3: every new gem enters through the mouth — a completion drop
        // from the scene top down the neck, any other just under the mouth —
        // never from a side wall or the floor, whatever the phone's pose.
        let entryPhase: EntryPhase?
        if origin == .sceneTop {
            let entryRange = allowedHorizontalRange(at: size.height, radius: node.radius)
            node.position = CGPoint(
                x: (entryRange.lowerBound + entryRange.upperBound) / 2,
                y: size.height
            )
            aboveEntryPebbleIDs.insert(descriptor.id)
            // The bottle has a horizontal containment edge across its
            // mouth. Ignore walls only during this centered entry, then
            // rejoin ordinary containment once the whole body is inside.
            node.physicsBody?.categoryBitMask = CompletionEntryPhysics.category
            node.physicsBody?.collisionBitMask &= ~JarPhysicsCategory.wall
            node.physicsBody?.contactTestBitMask &= ~JarPhysicsCategory.wall
            entryPhase = .throughMouth
        } else {
            node.position = CGPoint(
                x: interiorRect.midX + min(max(horizontalUnit, -1), 1) * xRange,
                y: interiorRect.maxY - node.radius
            )
            // Just under the mouth. Gems the gravity presses against the
            // cap there (held upside down) are passed first, like a
            // completion drop past the collar; a pile leaning on a wall
            // that lies across the mouth is waited on in the neck (review
            // S2); under a downward gravity an overlapping gem joins at
            // once, as before F3.
            if let wait = mouthWaitY(for: node, x: node.position.x) {
                node.position.y = wait
                entryPhase = .heldAtMouth(since: lastSceneUpdateTime)
            } else if JarGravityMapping.pullsTowardTheMouth(appliedGravityVector), overlapsRestingBody(node) {
                entryPhase = .clearingPile(since: lastSceneUpdateTime)
            } else {
                entryPhase = nil
            }
        }
        node.physicsBody?.velocity = CGVector(
            dx: origin == .sceneTop ? 0 : CGFloat.random(
                in: -Constants.Jar.dropHorizontalSpeed ... Constants.Jar.dropHorizontalSpeed
            ),
            dy: Constants.Jar.dropVerticalSpeed
        )
        node.physicsBody?.angularVelocity = CGFloat.random(
            in: -Constants.Jar.dropHorizontalSpeed ... Constants.Jar.dropHorizontalSpeed
        )
        insertPebble(node)
        if let entryPhase {
            beginEntryRitual(for: node, phase: entryPhase)
            if case .heldAtMouth = entryPhase {
                node.physicsBody?.velocity = .zero
                node.physicsBody?.angularVelocity = 0
            }
        }
        // Onboarding's timed arc still begins at the mouth. Its body keeps
        // the entry masks until it has passed the collar.
        startTrialArc(for: node)
        if origin == .sceneTop {
            completionDropSequence &+= 1
            completionDropMaximumFall = 0
            completionDropHasLanded = node.hasLanded
            completionDropTracking = node.hasLanded ? nil : CompletionDropTracking(
                pebbleID: descriptor.id,
                startY: node.position.y
            )
        }
        publishPhysicalContentChangeIfNeeded()
        resetIdleObservation()
    }

    private func updateCompletionDropTrackingIfNeeded() {
        guard let tracking = completionDropTracking,
              let pebble = livePebbles.first(where: {
                  $0.descriptor.id == tracking.pebbleID
              })
        else { return }
        completionDropMaximumFall = max(
            completionDropMaximumFall,
            tracking.startY - pebble.position.y
        )
        if pebble.hasLanded {
            completionDropHasLanded = true
            completionDropTracking = nil
        }
    }

    // MARK: Entry ritual and landing (F3)

    /// Starts (or moves on) a new gem's entry ritual: the jar's own
    /// downward gravity (the entry field, not the phone's), no contacts
    /// reported, and collisions per phase — none above the collar (walls
    /// are passed at the mouth, gems ignored), walls and floor only inside
    /// (contained, passing resting gems).
    private func beginEntryRitual(for pebble: PebbleNode, phase: EntryPhase) {
        guard let body = pebble.physicsBody else { return }
        enteringPhases[pebble.descriptor.id] = phase
        refreshLidPresentation()
        slowNewGemSince[pebble.descriptor.id] = nil
        body.affectedByGravity = false
        body.fieldBitMask = CompletionEntryPhysics.fieldCategory
        body.categoryBitMask = CompletionEntryPhysics.category
        body.contactTestBitMask = 0
        switch phase {
        case .throughMouth:
            body.collisionBitMask = 0
        case .clearingPile:
            body.collisionBitMask = JarPhysicsCategory.wall | JarPhysicsCategory.floor
        case .heldAtMouth:
            // Still, touching nothing, pulled by nothing: placed each frame.
            body.collisionBitMask = 0
            body.fieldBitMask = 0
            body.velocity = .zero
            body.angularVelocity = 0
        }
    }

    /// Ends the ritual: an ordinary gem under the phone's gravity, keeping
    /// its momentum (held sideways it drifts to that wall; upside down it
    /// is pulled back to the invisible cap). Nothing for a gem not in it.
    private func finishEntryRitual(for pebble: PebbleNode) {
        guard enteringPhases.removeValue(forKey: pebble.descriptor.id) != nil,
              let body = pebble.physicsBody
        else { return }
        refreshLidPresentation()
        body.affectedByGravity = true
        body.fieldBitMask = 0
        body.categoryBitMask = JarPhysicsCategory.pebble
        let contained = JarPhysicsCategory.pebble | JarPhysicsCategory.wall | JarPhysicsCategory.floor
        body.collisionBitMask = contained
        body.contactTestBitMask = contained
    }

    /// Advances every ritual after a physics step. Above the collar the gem
    /// is held in the neck (walls are off there, so nothing may carry it
    /// sideways past them); once its whole body is under the collar it is
    /// inside the walls, and it joins the jar at once — or, into a pile the
    /// gravity presses against the cap, as soon as it overlaps no other gem,
    /// the gravity turns away from the mouth, or `clearingTimeout` passes.
    private func advanceEntryRituals() {
        guard !enteringPhases.isEmpty else { return }
        let now = lastSceneUpdateTime
        let entering = livePebbles.filter { enteringPhases[$0.descriptor.id] != nil }
        if entering.count < enteringPhases.count {
            // A body removed mid-ritual (restore, rotation, a fusion).
            let live = Set(entering.map(\.descriptor.id))
            enteringPhases = enteringPhases.filter { live.contains($0.key) }
        }
        for pebble in entering {
            guard let phase = enteringPhases[pebble.descriptor.id],
                  let body = pebble.physicsBody
            else { continue }
            switch phase {
            case .throughMouth:
                let neck = allowedHorizontalRange(at: pebble.position.y, radius: pebble.radius)
                if !neck.contains(pebble.position.x) {
                    pebble.position.x = min(max(pebble.position.x, neck.lowerBound), neck.upperBound)
                }
                if body.velocity.dx != 0 { body.velocity.dx = 0 }
                // Review S2: a pile leaning on a wall across the mouth is
                // waited on where the gem meets it in the neck.
                if let wait = mouthWaitY(for: pebble, x: pebble.position.x), pebble.position.y <= wait {
                    pebble.position.y = wait
                    beginEntryRitual(for: pebble, phase: .heldAtMouth(since: now))
                    continue
                }
                guard pebble.position.y + pebble.radius <= interiorRect.maxY else { continue }
                if JarGravityMapping.pullsTowardTheMouth(appliedGravityVector), overlapsRestingBody(pebble) {
                    beginEntryRitual(for: pebble, phase: .clearingPile(since: now))
                } else {
                    finishEntryRitual(for: pebble)
                }
            case let .clearingPile(since):
                if !JarGravityMapping.pullsTowardTheMouth(appliedGravityVector)
                    || !overlapsRestingBody(pebble)
                    || now < since {
                    finishEntryRitual(for: pebble)
                } else if now - since >= CompletionEntryPhysics.clearingTimeout {
                    entryClearingTimeoutCount &+= 1
                    finishEntryRitual(for: pebble)
                }
            case let .heldAtMouth(since):
                body.velocity = .zero
                body.angularVelocity = 0
                if let wait = mouthWaitY(for: pebble, x: pebble.position.x) {
                    // The pile may shift under it (a gem settling, the
                    // phone turning a little): it keeps resting on it.
                    pebble.position.y = wait
                    if !pebble.hasLanded, now >= since, now - since >= CompletionEntryPhysics.heldLandingDelay {
                        land(pebble, impactSpeed: 0, at: CGPoint(x: pebble.position.x, y: pebble.position.y - pebble.radius), finishingEntry: false)
                    }
                } else {
                    // Room where it joins, or a gravity that no longer
                    // leans the pile on a wall: it goes on down the neck
                    // from where it waited, and joins at the collar.
                    beginEntryRitual(for: pebble, phase: .throughMouth)
                    body.velocity = .zero
                }
            }
        }
        refreshLidPresentation()
    }

    /// Review S2: where a gem entering through the mouth at `x` must wait in
    /// the neck (the scene y of its centre), or nil when it may go on. It
    /// waits only while the gravity leans the pile on a wall (neither on
    /// the floor nor toward the mouth, where the entry passes the pile,
    /// `clearingPile`) and joining just under the collar
    /// (`interiorRect.maxY − r`) would overlap a gem already in the jar; it
    /// then rests on the highest of those gems, on the neck's line at `x`.
    private func mouthWaitY(for pebble: PebbleNode, x: CGFloat) -> CGFloat? {
        let gravity = appliedGravityVector
        guard !JarGravityMapping.restsOnTheFloor(gravity),
              !JarGravityMapping.pullsTowardTheMouth(gravity)
        else { return nil }
        let joinY = interiorRect.maxY - pebble.radius
        let others = livePebbles.filter { other in
            other.descriptor.id != pebble.descriptor.id
                && other.physicsBody != nil
                && enteringPhases[other.descriptor.id]?.isInTheNeck != true
        }
        var y = joinY
        // Raise the gem past every gem it would overlap on that line, until
        // it overlaps none (each pass clears at least one).
        for _ in 0 ... others.count {
            var raised = false
            for other in others {
                let reach = pebble.radius + other.radius - CompletionEntryPhysics.overlapTolerance
                let dx = other.position.x - x
                guard abs(dx) < reach else { continue }
                let half = (reach * reach - dx * dx).squareRoot()
                if y > other.position.y - half, y < other.position.y + half {
                    y = other.position.y + half
                    raised = true
                }
            }
            if !raised { break }
        }
        guard y.isFinite, y > joinY + 0.5 else { return nil }
        return min(y, size.height + pebble.radius)
    }

    /// Whether `pebble` overlaps another live body already in the jar
    /// (bodies still above the collar do not count).
    private func overlapsRestingBody(_ pebble: PebbleNode) -> Bool {
        let id = pebble.descriptor.id
        return livePebbles.contains { other in
            guard other.descriptor.id != id,
                  other.physicsBody != nil,
                  enteringPhases[other.descriptor.id]?.isInTheNeck != true
            else { return false }
            let reach = pebble.radius + other.radius - CompletionEntryPhysics.overlapTolerance
            return hypot(other.position.x - pebble.position.x, other.position.y - pebble.position.y) < reach
        }
    }

    /// Where across the mouth an interior drop enters (−1…1 of
    /// `dropHorizontalRangeFraction`): random, or fixed by a test.
    private func interiorDropHorizontalUnit() -> CGFloat {
#if DEBUG
        if let unit = interiorDropHorizontalUnitForTesting { return min(max(unit, -1), 1) }
#endif
        return CGFloat.random(in: -1 ... 1)
    }

#if DEBUG
    /// Fixes where interior drops enter across the mouth (tests).
    var interiorDropHorizontalUnitForTesting: CGFloat?

    /// The entry-ritual phase of a gem (tests): "throughMouth",
    /// "clearingPile", or nil for a gem not in its ritual.
    func entryPhaseNameForTesting(_ id: UUID) -> String? {
        switch enteringPhases[id] {
        case .throughMouth: "throughMouth"
        case .clearingPile: "clearingPile"
        case .heldAtMouth: "heldAtMouth"
        case nil: nil
        }
    }
#endif

    private func forgetEntryState(for ids: Set<UUID>) {
        for id in ids {
            enteringPhases[id] = nil
            slowNewGemSince[id] = nil
        }
        refreshLidPresentation()
    }

    /// The applied gravity's direction, or the jar's own down while it is
    /// too weak to have one (`JarGravityMapping.weakGravityMagnitude`).
    private var gravityDirection: CGVector {
        let gravity = appliedGravityVector
        let magnitude = hypot(gravity.dx, gravity.dy)
        guard magnitude.isFinite, magnitude >= JarGravityMapping.weakGravityMagnitude else {
            return CGVector(dx: 0, dy: -1)
        }
        return CGVector(dx: gravity.dx / magnitude, dy: gravity.dy / magnitude)
    }

    /// Whether gravity presses `pebble` against a contact at `point`: the
    /// point lies within 60° of straight down (along the applied gravity)
    /// from its center. Under the default gravity only a floor corner
    /// qualifies, so wall contacts land nothing new there.
    private func gravityPresses(_ pebble: PebbleNode, toward point: CGPoint) -> Bool {
        let gravity = appliedGravityVector
        let magnitude = hypot(gravity.dx, gravity.dy)
        guard magnitude.isFinite, magnitude >= JarGravityMapping.weakGravityMagnitude else { return false }
        let dx = point.x - pebble.position.x
        let dy = point.y - pebble.position.y
        let distance = hypot(dx, dy)
        guard distance > 0.001, distance.isFinite else { return false }
        return (dx * gravity.dx + dy * gravity.dy) / (distance * magnitude) >= 0.5
    }

    /// Marks `pebble` landed and delivers its landing (sound, haptics,
    /// light and Home's landing callback), unless its landing is muted.
    /// A gem waiting at the mouth (`EntryPhase.heldAtMouth`) lands there
    /// without `finishingEntry`: it keeps waiting until there is room.
    private func land(
        _ pebble: PebbleNode,
        impactSpeed: CGFloat,
        at point: CGPoint,
        finishingEntry: Bool = true
    ) {
        pebble.markLanded()
        if scheduledJarScale != nil {
            // Rescaling inside the contact callback would resize bodies
            // mid-step; the next update applies it.
            appliesScheduledJarScale = true
        }
        if finishingEntry { finishEntryRitual(for: pebble) }
        aboveEntryPebbleIDs.remove(pebble.descriptor.id)
        slowNewGemSince[pebble.descriptor.id] = nil
        updateCompletionDropTrackingIfNeeded()
        absorbTimeLanding(pebble)
        if mutedLandingIDs.remove(pebble.descriptor.id) != nil { return }
        deliverLandingFeedback(
            for: pebble,
            speed: max(impactSpeed, Constants.Jar.minimumLandingSpeed),
            point: point
        )
    }

    /// F3 landing fallback: a new gem that has come to rest without a
    /// landing contact lands once it has stayed slower than
    /// `restingLandingSpeed` for `restingLandingDelay` of scene time. Held
    /// sideways or upside down it may come to rest against a wall or the
    /// cap it already touched, on a gem that had not landed yet, or float
    /// while the flat-phone blend passes through zero gravity; Home's
    /// receipts, the onboarding trial and the completion-drop guard all
    /// wait for this landing, so it must never starve. Under the default
    /// gravity a new gem is slow only once a landing contact has landed it.
    /// Returns true when a landing may have changed the live bodies.
    private func landRestingNewGemsIfNeeded(in pebbles: [PebbleNode]) -> Bool {
        var landed = false
        let now = lastSceneUpdateTime
        for pebble in pebbles where !pebble.hasLanded {
            let id = pebble.descriptor.id
            guard enteringPhases[id] == nil, let body = pebble.physicsBody else {
                slowNewGemSince[id] = nil
                continue
            }
            let speed = hypot(body.velocity.dx, body.velocity.dy)
            guard speed.isFinite, speed <= Self.restingLandingSpeed else {
                slowNewGemSince[id] = nil
                continue
            }
            guard let since = slowNewGemSince[id], since <= now else {
                slowNewGemSince[id] = now
                continue
            }
            guard now - since >= Self.restingLandingDelay else { continue }
            landed = true
            let down = gravityDirection
            land(
                pebble,
                impactSpeed: speed,
                at: CGPoint(
                    x: pebble.position.x + down.dx * pebble.radius,
                    y: pebble.position.y + down.dy * pebble.radius
                )
            )
        }
        return landed
    }

    // MARK: Gestures in the gravity frame (F3)

    /// The axes taps, shakes and nudges throw along: up against the applied
    /// gravity, across it (the screen's axes for an upright phone).
    private var gestureFrame: JarGestureFrame {
        JarGestureFrame(gravity: appliedGravityVector)
    }

    /// The gems a gesture may move: never one still in its entry ritual.
    private var gesturePebbles: [PebbleNode] {
        guard !enteringPhases.isEmpty else { return livePebbles }
        return livePebbles.filter { enteringPhases[$0.descriptor.id] == nil }
    }

    /// How far a body of `radius` at `point` can travel along the unit
    /// `direction` before it meets the containment (the walls with their
    /// shoulders at its height, the floor, the mouth). Straight up this is
    /// the former upward room, `interior.maxY − r − y`; sideways the room
    /// to that wall.
    private func containmentRoom(
        from point: CGPoint,
        radius: CGFloat,
        along direction: CGVector
    ) -> CGFloat {
        let horizontal = allowedHorizontalRange(at: point.y, radius: radius)
        let epsilon: CGFloat = 1e-9
        var room = CGFloat.greatestFiniteMagnitude
        if direction.dx > epsilon {
            room = min(room, (horizontal.upperBound - point.x) / direction.dx)
        } else if direction.dx < -epsilon {
            room = min(room, (point.x - horizontal.lowerBound) / -direction.dx)
        }
        if direction.dy > epsilon {
            room = min(room, (interiorRect.maxY - radius - point.y) / direction.dy)
        } else if direction.dy < -epsilon {
            room = min(room, (point.y - currentFloorY - radius) / -direction.dy)
        }
        guard room.isFinite, room < .greatestFiniteMagnitude else { return 0 }
        return max(0, room)
    }

    /// `velocity` with its component along the unit `axis` set to
    /// `component` and the rest kept: exactly `(dx, component)` along the
    /// upright axis.
    nonisolated static func velocity(
        _ velocity: CGVector,
        withComponent component: CGFloat,
        along axis: CGVector
    ) -> CGVector {
        let current = velocity.dx * axis.dx + velocity.dy * axis.dy
        let rest = CGVector(dx: velocity.dx - axis.dx * current, dy: velocity.dy - axis.dy * current)
        return CGVector(dx: rest.dx + axis.dx * component, dy: rest.dy + axis.dy * component)
    }

    @discardableResult
    private func beginBakeIfNeeded(force: Bool, in snapshot: [PebbleNode]? = nil) -> Bool {
        guard !isBakeInProgress else { return true }
        let persistenceHandler: (JarBakeRequest) -> Void
        if let onAggregateRequested {
            persistenceHandler = onAggregateRequested
        } else if let onBakeRequested {
            persistenceHandler = onBakeRequested
        } else {
            // Never begin a destructive visual transaction without an owner
            // capable of persisting it.
            return false
        }
        // Fusion is a study-history operation, not a consequence of a random
        // SpriteKit resting position. Stable chronology and UUID ordering make
        // the same ten sources fuse on every device and after every relaunch.
        let eligible = snapshot ?? bakeEligiblePebbles
        guard eligible.allSatisfy(\.hasLanded) else { return false }
        let pebbles = eligible.sorted {
            if $0.descriptor.createdAt == $1.descriptor.createdAt {
                return $0.descriptor.id.uuidString < $1.descriptor.id.uuidString
            }
            return $0.descriptor.createdAt < $1.descriptor.createdAt
        }
        guard let selected = aggregationSelection(from: pebbles, force: force),
              let request = JarAggregateRequest(
            pebbles: selected.map(\.descriptor),
            innerWidth: interiorRect.width
              )
        else { return false }
        guard !suspendedAggregateIDs.contains(request.id) else { return false }

        let center = selected.reduce(CGPoint.zero) { partial, pebble in
            CGPoint(x: partial.x + pebble.position.x, y: partial.y + pebble.position.y)
        }
        let formationPoint = CGPoint(
            x: center.x / CGFloat(selected.count),
            y: center.y / CGFloat(selected.count)
        )

        isBakeInProgress = true
        hasReportedHardLimit = false
        let bakeToken = UUID()
        activeBake = ActiveBake(
            token: bakeToken,
            request: request,
            sourceNodes: selected,
            formationPoint: formationPoint,
            persistenceHandler: persistenceHandler
        )
        selected.forEach { $0.markForBake() }
        publishPhysicalContentChangeIfNeeded()
        onCapacityEvent?(.bakeStarted(request))

        if reduceMotion {
            completeActiveBake(token: bakeToken)
        } else {
            // 標準 0.52 s; 控えめ converges in 0.32 s (D17).
            let formation = effects.fusion.formation
            // Round 12: the core's labels step aside while the ten meet
            // and their crystal flashes (formation + about 0.4 s).
            holdFusionSpotlight(for: formation + Self.fusionSpotlightTail)
            selected.forEach { pebble in
                // The ten stay solid and brighten as they meet (additive
                // light and a short trail); only the last 28 % fades, as
                // the crystal takes their place.
                pebble.run(
                    .group([
                        .sequence([
                            .wait(forDuration: formation * 0.72),
                            .fadeOut(withDuration: formation * 0.28)
                        ]),
                        .move(to: formationPoint, duration: formation),
                        .scale(
                            to: Constants.Jar.bakePebbleFinalScale * pebble.xScale,
                            duration: formation
                        )
                    ])
                )
                addConvergenceLight(to: pebble, toward: formationPoint, duration: formation)
            }
            DispatchQueue.main.asyncAfter(
                deadline: .now() + formation
            ) { [weak self] in
                self?.completeActiveBake(token: bakeToken)
            }
        }
        return true
    }

    /// How long the core's labels stay aside after the ten have met.
    static let fusionSpotlightTail: TimeInterval = 0.4

    /// Lights the fusion spotlight for `duration`. A later fusion takes it
    /// over: only the newest hold's timer turns it off.
    func holdFusionSpotlight(for duration: TimeInterval) {
        fusionSpotlightToken &+= 1
        let token = fusionSpotlightToken
        isFusionSpotlightActive = true
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.fusionSpotlightToken == token else { return }
                self.isFusionSpotlightActive = false
            }
        }
    }

    /// A converging gem's own light (round 12): an additive halo in its
    /// glint colour that swells over the first 60 % of the formation
    /// (+0.15 L or so on the gem), and a trail about 0.12 s of travel long
    /// behind it. Children of the gem, so they leave with it.
    private func addConvergenceLight(to pebble: PebbleNode, toward point: CGPoint, duration: TimeInterval) {
        guard Self.allowsAmbientSparkle, duration > 0 else { return }
        let tint = GemTone(hex: pebble.descriptor.colorHex, muted: !pebble.descriptor.isMeasured, glass: false)
            .glintUIColor
        let radius = pebble.localRadius
        let halo = SKSpriteNode(texture: GemArtwork.haloTexture, size: CGSize(width: radius * 2.8, height: radius * 2.8))
        halo.name = "drop.fusionConverge"
        halo.color = tint
        halo.colorBlendFactor = 1
        halo.blendMode = .add
        lightEdgeFade.apply(to: halo)
        halo.alpha = 0
        halo.zPosition = 2
        pebble.addChild(halo)
        halo.run(.fadeAlpha(to: 0.62 * effects.haloScale, duration: duration * 0.6))

        let dx = point.x - pebble.position.x
        let dy = point.y - pebble.position.y
        let distance = hypot(dx, dy)
        guard distance > radius else { return }
        // In the gem's own (scaled, rotated) frame.
        let scale = max(pebble.xScale, 0.0001)
        let length = min(distance / scale * 0.12 / duration, radius * 3)
        let trail = SKSpriteNode(texture: GemArtwork.haloTexture, size: CGSize(width: length + radius, height: radius * 0.9))
        trail.name = "drop.fusionTrail"
        trail.anchorPoint = CGPoint(x: 1, y: 0.5)
        trail.position = .zero
        trail.zRotation = atan2(dy, dx) - pebble.zRotation
        trail.color = tint
        trail.colorBlendFactor = 1
        trail.blendMode = .add
        lightEdgeFade.apply(to: trail)
        trail.alpha = 0
        trail.zPosition = 1.5
        pebble.addChild(trail)
        trail.run(.fadeAlpha(to: 0.5 * effects.haloScale, duration: 0.12))
    }

    /// Commits exactly the aggregation transaction captured before source nodes
    /// were removed from physics. The normal deadline and a mid-animation
    /// Reduce Motion change share this token-guarded completion path.
    private func completeActiveBake(token: UUID) {
        guard let activeBake, activeBake.token == token else { return }
        let request = activeBake.request
        let formationPoint = activeBake.formationPoint
        activeBake.sourceNodes.forEach { source in
            source.removeAllActions()
            source.removeFromParent()
        }

        let descriptor = request.outputDescriptor
        let needsCrystal = !livePebbles.contains(where: { $0.descriptor.id == descriptor.id })
        // D4: ten bodies became one, so A0 fell and the pile may grow back
        // (fusion adds; it never empties the jar). The crystal is born at
        // the new scale while its neighbours grow toward it.
        let fusedScale = resolvedJarScale(adding: needsCrystal ? [descriptor] : [])
        if needsCrystal {
            _ = acceptedPebbleIDs.insert(descriptor.id)
            let aggregateNode = makePebbleNode(descriptor, studyScale: fusedScale)
            aggregateNode.position = CGPoint(
                x: min(
                    max(
                        formationPoint.x,
                        interiorRect.minX + aggregateNode.radius
                    ),
                    interiorRect.maxX - aggregateNode.radius
                ),
                y: min(
                    max(
                        formationPoint.y,
                        currentFloorY + aggregateNode.radius
                    ),
                    interiorRect.maxY - aggregateNode.radius
                )
            )
            aggregateNode.setScale(0.38 * aggregateNode.jarScale)
            aggregateNode.alpha = 0.25
            // A small lift against gravity (F3; straight up when upright).
            let up = gestureFrame.up
            aggregateNode.physicsBody?.velocity = CGVector(
                dx: up.dx * Constants.Jar.aggregateBirthImpulse,
                dy: up.dy * Constants.Jar.aggregateBirthImpulse
            )
            insertPebble(aggregateNode)
            presentFusionFinale(for: aggregateNode)
        }
        applyJarScale(fusedScale, animated: true)
        refreshPileLight()
        publishPhysicalContentChangeIfNeeded()
        let persistenceHandler = activeBake.persistenceHandler
        self.activeBake = nil
        isBakeInProgress = false
        persistenceHandler(request)
        onCapacityEvent?(.bakeCompleted(request))
        resetIdleObservation()
        resumeSimulation()
    }

    private func needsAggregation(in snapshot: [PebbleNode]? = nil) -> Bool {
        guard timeFusionSnapshot == nil else { return false }
        let eligible = snapshot ?? bakeEligiblePebbles
        guard StrataMath.shouldRollUpAggregateLevel(count: eligible.count) else { return false }
        // Every complete decimal group is a meaningful progress beat. Waiting
        // for physical capacity made the first ×10 crystal appear only after
        // roughly 120 normal sessions, hiding early progress for weeks.
        // Only the transaction itself needs the actual groups and their
        // chronological order. The per-frame check can stop at the first ten.
        var counts: [Int: Int] = [:]
        for pebble in eligible {
            let level = pebble.descriptor.aggregateLevel
            let count = counts[level, default: 0] + 1
            if StrataMath.shouldRollUpAggregateLevel(count: count) { return true }
            counts[level] = count
        }
        return false
    }

    private func aggregationSelection(
        from pebbles: [PebbleNode],
        force _: Bool
    ) -> [PebbleNode]? {
        guard timeFusionSnapshot == nil else { return nil }
        let groups = Dictionary(grouping: pebbles) { $0.descriptor.aggregateLevel }
        let rollUpLevel = groups.keys
            .filter { (groups[$0]?.count ?? 0) >= Constants.Jar.aggregateFanIn }
            .min()
        if let rollUpLevel, let candidates = groups[rollUpLevel] {
            return Array(candidates.prefix(Constants.Jar.aggregateFanIn))
        }
        return nil
    }

    private func cancelActiveBakeForRestore() {
        guard let activeBake else { return }
        self.activeBake = nil
        isBakeInProgress = false
        hasReportedHardLimit = false
        _ = activeBake
    }

    private func reportApproachingCapacity() {
        let queuedRadii = dropQueue
            .filter(\.descriptor.participatesInBake)
            .map { Double($0.descriptor.radius) }
        let units = StrataMath.capacityUnits(
            pebbleRadii: bakeEligibleRadii + queuedRadii
        )
        let occupancyPercent = min(
            100,
            max(0, Int((units / Constants.Jar.bakeCapacityUnits * 100).rounded(.down)))
        )
        let remainingPercent = max(0, 100 - occupancyPercent)
        guard remainingPercent > 0 else { return }
        onCapacityEvent?(
            .approachingBake(
                physicalCount: physicalPebbleCount,
                occupancyPercent: occupancyPercent,
                remainingPercent: remainingPercent
            )
        )
    }

    private func deliverLandingFeedback(
        for pebble: PebbleNode,
        speed: CGFloat,
        point: CGPoint
    ) {
        // These are intentionally adjacent: sound, haptic and particles begin in the same
        // SpriteKit contact callback/frame even when one output has been disabled.
        soundSynth.playThud(impactSpeed: speed)
        haptics.playLanding(impactSpeed: speed)
        if pebble.gemRung != nil, !pebble.descriptor.isTutorial {
            spawnLandingLight(at: point, pebble: pebble)
        } else {
            spawnDust(at: point, color: pebble.subjectColor)
        }
        shakeCamera(impactSpeed: speed)

        switch presentationKind(for: pebble.descriptor) {
        case .normal:
            if pebble.descriptor.isAchievement {
                soundSynth.playGold()
                haptics.playGold()
                spawnSparks(at: point, color: JarPalette.goldHighlight, mark: "✦")
            }
        case .gold:
            if rareRewardMode.usesEnhancedPresentation {
                soundSynth.playGold()
                haptics.playGold()
                spawnSparks(at: point, color: JarPalette.gold, mark: "✦")
            }
        case .prism:
            if rareRewardMode.usesEnhancedPresentation {
                soundSynth.playPrism()
                haptics.playPrism()
                spawnSparks(at: point, color: .white, mark: "◇")
            }
        }
        // Aggregate formation already has one completion event/toast. Its
        // physical landing keeps sound, haptics and dust but must not masquerade
        // as a newly earned study session at the feature boundary.
        if !pebble.descriptor.isAggregate && !pebble.descriptor.isScreenTimeObstacle {
            onLanding?(
                JarLandingEvent(
                    pebble: pebble.descriptor,
                    impactSpeed: speed,
                    position: point
                )
            )
        }
        resetIdleObservation()
    }

    private func playSensoryFeedback(
        trigger: JarSensoryTrigger,
        samples: [JarSensorySample],
        strength: Double,
        userInitiated: Bool
    ) {
        sensorySequence &+= 1
        let plan = JarSensoryPolicy.plan(
            trigger: trigger,
            samples: samples,
            gestureStrength: strength,
            abundanceCount: physicalPebbleCount,
            seed: sensorySequence
        )
        soundSynth.playClinks(plan.clinks, userInitiated: userInitiated)
        haptics.playJarFeedback(plan)

        guard userInitiated else { return }
        interactionCollisionBudget.begin(
            uptime: ProcessInfo.processInfo.systemUptime,
            muteDuration: Constants.Jar.interactionCollisionMuteDuration,
            followUpDuration: Constants.Jar.interactionCollisionFollowUpDuration,
            soundLimit: Constants.Jar.interactionCollisionMaximumSounds,
            hapticLimit: Constants.Jar.interactionCollisionMaximumHaptics
        )
    }

    private func secondaryFeedback(
        for contact: SKPhysicsContact,
        pebbles: [PebbleNode]
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        guard interactionCollisionBudget.isOpen(uptime: now) else { return }

        let velocities = pebbles.compactMap { $0.physicsBody?.velocity }
        let relativeSpeed: CGFloat
        if velocities.count >= 2 {
            relativeSpeed = hypot(
                velocities[0].dx - velocities[1].dx,
                velocities[0].dy - velocities[1].dy
            )
        } else if let velocity = velocities.first {
            relativeSpeed = hypot(velocity.dx, velocity.dy)
        } else {
            relativeSpeed = 0
        }
        let impulseSpeed = pebbles.compactMap { pebble -> CGFloat? in
            guard let mass = pebble.physicsBody?.mass, mass.isFinite, mass > 0 else {
                return nil
            }
            return contact.collisionImpulse / CGFloat(mass)
        }.max() ?? 0
        let impactSpeed = max(relativeSpeed, impulseSpeed)
        guard impactSpeed.isFinite,
              impactSpeed >= Constants.Sound.gemMinimumCollisionSpeed
        else { return }

        sensorySequence &+= 1
        let plan = JarSensoryPolicy.plan(
            trigger: .collision,
            samples: pebbles.map {
                JarSensorySample(radius: Double($0.sensoryRadius), coupling: 1)
            },
            gestureStrength: Double(min(max(impactSpeed / 8, 0.08), 1)),
            abundanceCount: physicalPebbleCount,
            seed: sensorySequence
        )
        let decision = interactionCollisionBudget.consume(
            uptime: now,
            soundReady: now - lastSecondarySoundUptime >= plan.soundCooldown,
            hapticReady: now - lastSecondaryHapticUptime >= plan.hapticCooldown
        )
        if decision.playSound {
            lastSecondarySoundUptime = now
            soundSynth.playClinks(plan.clinks, userInitiated: false)
        }
        if decision.playHaptic {
            lastSecondaryHapticUptime = now
            haptics.playJarFeedback(plan)
        }
    }

    private func spawnDust(at point: CGPoint, color: UIColor) {
        guard !reduceMotion else { return }
        let beat = effects.landing
        let count = beat.sparkCount(standard: Constants.Jar.dustCount)
        let lifetime = Constants.Jar.dustLifetime * beat.particleLifetimeScale
        for index in 0..<count {
            let angle = CGFloat(index) / CGFloat(max(count, 1)) * .pi
            let particle = SKShapeNode(
                circleOfRadius: Constants.Jar.measuredRadius * Constants.Jar.dustRadiusScale
            )
            particle.name = "drop.dust"
            particle.fillColor = color.withAlphaComponent(Constants.Jar.dustOpacity)
            particle.strokeColor = .clear
            particle.position = point
            particle.zPosition = JarZPosition.effect
            worldNode.addChild(particle)

            let distance = Constants.Jar.measuredRadius * (
                Constants.Jar.dustDistanceBase
                    + CGFloat(index % 3) * Constants.Jar.dustDistanceStep
            ) * beat.particleReach
            let destination = CGPoint(
                x: cos(angle) * distance,
                y: sin(angle) * distance
                    + Constants.Jar.measuredRadius * Constants.Jar.dustVerticalScale
            )
            particle.run(
                .sequence([
                    .group([
                        .moveBy(
                            x: destination.x,
                            y: destination.y,
                            duration: lifetime
                        ),
                        .fadeOut(withDuration: lifetime),
                        .scale(
                            to: Constants.Jar.dustFinalScale,
                            duration: lifetime
                        )
                    ]),
                    .removeFromParent()
                ])
            )
        }
    }

    private func spawnSparks(at point: CGPoint, color: UIColor, mark: String) {
        guard !reduceMotion else { return }
        let beat = effects.landing
        let count = beat.sparkCount(standard: Constants.Jar.goldSparkCount)
        let lifetime = Constants.Jar.goldPreDropDuration * beat.particleLifetimeScale
        for index in 0..<count {
            let angle = CGFloat(index) / CGFloat(max(count, 1)) * .pi * 2
            let spark = SKLabelNode(fontNamed: "HiraginoSans-W6")
            spark.name = "drop.spark"
            spark.text = mark
            spark.fontSize = Constants.Jar.measuredRadius * Constants.Jar.sparkFontScale
            spark.fontColor = color
            spark.position = point
            spark.zPosition = JarZPosition.effect
            worldNode.addChild(spark)
            let distance = Constants.Jar.touchRadius * Constants.Jar.sparkDistanceScale
                * beat.particleReach
            spark.run(
                .sequence([
                    .group([
                        .moveBy(
                            x: cos(angle) * distance,
                            y: sin(angle) * distance,
                            duration: lifetime
                        ),
                        .fadeOut(withDuration: lifetime),
                        .scale(
                            to: Constants.Jar.sparkFinalScale,
                            duration: lifetime
                        )
                    ]),
                    .removeFromParent()
                ])
            )
        }
    }

    private func showSpecialAnticipation(
        for descriptor: PebbleDescriptor,
        horizontalUnit: CGFloat
    ) {
        guard !reduceMotion,
              descriptor.isAchievement || rareRewardMode.usesEnhancedPresentation
        else { return }
        let effectName = descriptor.isAchievement
            ? "drop.anticipation"
            : "drop.anticipation.rare"
        let color: UIColor
        if descriptor.isAchievement {
            color = JarPalette.goldHighlight
        } else {
            switch presentationKind(for: descriptor) {
            case .normal: return
            case .gold: color = JarPalette.gold
            case .prism: color = .white
            }
        }
        let xRange = interiorRect.width * Constants.Jar.dropHorizontalRangeFraction
        let destination = CGPoint(
            x: interiorRect.midX + min(max(horizontalUnit, -1), 1) * xRange,
            y: interiorRect.maxY
        )
        let herald = SKLabelNode(fontNamed: "AvenirNext-Bold")
        herald.name = effectName
        herald.text = presentationKind(for: descriptor) == .prism ? "◇" : "✦"
        herald.fontSize = Constants.Jar.measuredRadius * 1.15
        herald.fontColor = color
        herald.alpha = 0.24
        herald.setScale(0.45)
        herald.position = destination
        herald.zPosition = JarZPosition.effect
        worldNode.addChild(herald)
        herald.run(
            .sequence([
                .group([
                    .fadeAlpha(to: 0.92, duration: Constants.Jar.goldPreDropDuration * 0.55),
                    .scale(to: 1.08, duration: Constants.Jar.goldPreDropDuration)
                ]),
                .removeFromParent()
            ])
        )

        for index in 0..<Constants.Jar.goldSparkCount {
            let angle = CGFloat(index) / CGFloat(max(Constants.Jar.goldSparkCount, 1)) * .pi * 2
            let start = CGPoint(
                x: destination.x + cos(angle) * Constants.Jar.touchRadius,
                y: destination.y + sin(angle) * Constants.Jar.touchRadius
            )
            let mote = SKShapeNode(
                circleOfRadius: Constants.Jar.measuredRadius * Constants.Jar.moteRadiusScale
            )
            mote.name = effectName
            mote.fillColor = color
            mote.strokeColor = .clear
            mote.glowWidth = Constants.Jar.measuredRadius * Constants.Jar.moteGlowScale
            mote.position = start
            mote.zPosition = JarZPosition.effect
            worldNode.addChild(mote)
            mote.run(
                .sequence([
                    .group([
                        .move(to: destination, duration: Constants.Jar.goldPreDropDuration),
                        .scale(
                            to: Constants.Jar.sparkFinalScale,
                            duration: Constants.Jar.goldPreDropDuration
                        )
                    ]),
                    .removeFromParent()
                ])
            )
        }
    }

    private func shakeCamera(impactSpeed: CGFloat) {
        guard !reduceMotion else { return }
        let beat = effects.landing
        let amplitude = min(
            Constants.Jar.screenShakeMaxAmplitude,
            Constants.Jar.screenShakeBaseAmplitude + impactSpeed
        ) * beat.cameraShake
        cameraNode.removeAction(forKey: ActionKey.cameraShake)
        cameraNode.position = cameraRestPosition
        let rest = cameraRestPosition
        let shake = SKAction.customAction(withDuration: beat.cameraShakeDuration) {
            [weak cameraNode] _, elapsed in
            let frames = CGFloat(elapsed) * CGFloat(Constants.Jar.targetFramesPerSecond)
            let current = amplitude * pow(Constants.Jar.screenShakeDecay, frames)
            cameraNode?.position = CGPoint(
                x: rest.x + CGFloat.random(in: -current ... current),
                y: rest.y + CGFloat.random(in: -current ... current)
            )
        }
        cameraNode.run(
            .sequence([
                shake,
                .run { [weak cameraNode] in cameraNode?.position = rest }
            ]),
            withKey: ActionKey.cameraShake
        )
    }

    /// Spontaneous flares while the scene is awake: at most three at once,
    /// at least `gemTwinkleInterval` apart, and 2.5 s between flares of one
    /// gem. The pick is a deterministic sequence hash weighted by glint count
    /// (higher rungs own more glints); there is no randomness and no reward
    /// meaning. Off at 控えめ (D17), with Reduce Motion, Low Power Mode and
    /// serious heat.
    private func updateGemTwinkles(now: TimeInterval) {
        guard effects.allowsSpontaneousTwinkle,
              Self.allowsAmbientSparkle,
              abs(now - lastGemTwinkleCheck) >= 0.15
        else { return }
        lastGemTwinkleCheck = now
        guard abs(now - lastGemTwinkleUptime) >= Constants.Jar.gemTwinkleInterval else { return }
        var candidates: [PebbleNode] = []
        var totalWeight = 0
        var activeCount = 0
        for case let pebble as PebbleNode in worldNode.children where pebble.canGemTwinkle {
            if pebble.isGemTwinkling {
                activeCount += 1
                continue
            }
            guard pebble.canGemTwinkle(at: now) else { continue }
            candidates.append(pebble)
            totalWeight += pebble.gemTwinkleWeight
        }
        guard activeCount < Constants.Jar.maximumConcurrentGemTwinkles,
              totalWeight > 0
        else { return }
        gemTwinkleSequence &+= 1
        var mixed = gemTwinkleSequence &* 0x9E37_79B9_7F4A_7C15
        mixed ^= mixed >> 29
        mixed &*= 0xBF58_476D_1CE4_E5B9
        mixed ^= mixed >> 32
        var pick = Int(mixed % UInt64(totalWeight))
        for pebble in candidates {
            pick -= pebble.gemTwinkleWeight
            if pick < 0 {
                pebble.playGemTwinkle(sequence: mixed >> 7, at: now)
                lastGemTwinkleUptime = now
                return
            }
        }
    }

    /// Ambient sparkle (flares, event particles) pauses in Low Power Mode and
    /// when the device is hot; static light stays.
    static var allowsAmbientSparkle: Bool {
        let info = ProcessInfo.processInfo
        return !info.isLowPowerModeEnabled
            && info.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    /// Recomputes the light the pile casts into the lower jar and marks the
    /// crystal holding the most grams. O(n), a few times a second while
    /// awake and once when the jar settles.
    ///
    /// Only the resting pile lights the jar. A moved gem must stay slow and
    /// in place for 0.2 s before it casts this light again, so the apex of a
    /// bounce cannot bring back a cloud at the old pile position. When every
    /// source moves, the old pool fades away; its new shape is placed before
    /// it fades in. A settled pile still eases small shape changes over 0.4 s.
    private func refreshPileLight(animated: Bool = true) {
        var minX = CGFloat.greatestFiniteMagnitude
        var maxX = -CGFloat.greatestFiniteMagnitude
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var weight: CGFloat = 0
        var heaviest: PebbleNode?
        var aggregates: [PebbleNode] = []
        var liveLightIDs: Set<UUID> = []
        for pebble in livePebbles where !pebble.isRemovedForBake
            && !pebble.descriptor.isScreenTimeObstacle
            && !pebble.descriptor.isTutorial {
            liveLightIDs.insert(pebble.descriptor.id)
            if pebble.descriptor.isAggregate {
                aggregates.append(pebble)
                if heaviest == nil || pebble.descriptor.grams > heaviest?.descriptor.grams ?? 0 {
                    heaviest = pebble
                }
            }
            guard castsPileLight(pebble, confirmedRest: !animated) else { continue }
            let r = pebble.radius
            minX = min(minX, pebble.position.x - r)
            maxX = max(maxX, pebble.position.x + r)
            minY = min(minY, pebble.position.y - r)
            maxY = max(maxY, pebble.position.y + r)
            let tone = GemTone(hex: pebble.descriptor.colorHex, muted: !pebble.descriptor.isMeasured, glass: false).halo
            let w = r * r
            red += tone.red * w
            green += tone.green * w
            blue += tone.blue * w
            weight += w
        }
        movingPileLightIDs.formIntersection(liveLightIDs)
        pileLightRestObservations = pileLightRestObservations.filter { liveLightIDs.contains($0.key) }
        aggregates.forEach { $0.setPileEmphasis($0 === heaviest) }
        guard weight > 0 else {
            hidePileLight(animated: animated)
            return
        }
        let mean = GemColor(red: red / weight, green: green / weight, blue: blue / weight)
        // Warm-biased (60 % #FF9E6B) so a blue/violet pile still reads as
        // lit rather than foggy.
        let color = mean.mixed(with: GemColor(hex: "#FF9E6B"), amount: 0.6).withAlpha(1)
        let target = Self.pileLightFrame(
            bodies: CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY),
            jar: outerJarRect,
            interior: interiorRect,
            bedTop: currentFloorY + (gemBed.map { $0.height(interiorHeight: interiorRect.height) } ?? 0),
            // The live gravity while awake: a pile returning to the floor
            // takes the floor band as the gravity turns (animated), not
            // with a jump when it rests (`pileRestsOnTheFloor` waits).
            seatedOnFloor: JarGravityMapping.restsOnTheFloor(pileGravityVector)
        )
        // The lit interior (JarStageArtwork) already glows toward the
        // floor, so the pile adds a softer light than before.
        let isReturningLight = pileGlowBaseAlpha == 0
        let canAnimate = animated && !isPaused && !reduceMotion
        pileGlowBaseAlpha = 0.45 * (reduceTransparency ? 0.45 : 1)
        if !canAnimate {
            pileGlowNode.removeAction(forKey: ActionKey.pileGlowVisibility)
            pileGlowNode.removeAction(forKey: "jar.pileGlow.pulse")
            pileGlowIsFadingOut = false
        }
        if !canAnimate || (!isReturningLight
            && pileGlowNode.action(forKey: "jar.pileGlow.pulse") == nil
            && pileGlowNode.action(forKey: ActionKey.pileGlowVisibility) == nil) {
            pileGlowNode.alpha = pileGlowBaseAlpha
        }
        pileGlowNode.removeAction(forKey: ActionKey.pileGlowShape)
        let isFirstLight = pileGlowNode.size.width < 1
        guard canAnimate, !isFirstLight, !isReturningLight else {
            pileGlowNode.color = color
            pileGlowNode.size = target.size
            pileGlowNode.position = CGPoint(x: target.midX, y: target.midY)
            if canAnimate, isReturningLight, !isFirstLight {
                pileGlowNode.removeAction(forKey: ActionKey.pileGlowVisibility)
                pileGlowNode.removeAction(forKey: "jar.pileGlow.pulse")
                pileGlowIsFadingOut = false
                pileGlowNode.alpha = 0
                let reveal = SKAction.fadeAlpha(to: pileGlowBaseAlpha, duration: 0.22)
                reveal.timingMode = .easeOut
                pileGlowNode.run(reveal, withKey: ActionKey.pileGlowVisibility)
            } else {
                pileGlowNode.alpha = pileGlowBaseAlpha
            }
            return
        }
        let duration: TimeInterval = 0.4
        let startColor = GemColor(pileGlowNode.color)
        let endColor = GemColor(color)
        let tint = SKAction.customAction(withDuration: duration) { node, elapsed in
            let t = CGFloat(elapsed / duration)
            (node as? SKSpriteNode)?.color = startColor.mixed(with: endColor, amount: t).withAlpha(1)
        }
        let resize = SKAction.resize(toWidth: target.width, height: target.height, duration: duration)
        let move = SKAction.move(to: CGPoint(x: target.midX, y: target.midY), duration: duration)
        [resize, move].forEach { $0.timingMode = .easeInEaseOut }
        pileGlowNode.run(.group([resize, move, tint]), withKey: ActionKey.pileGlowShape)
    }

    /// A departure invalidates the prior light immediately. The fade is not
    /// restarted on every physics frame, and a static/paused capture never
    /// keeps a partly faded pool or a landing pulse.
    private func hidePileLight(animated: Bool) {
        pileGlowBaseAlpha = 0
        pileGlowNode.removeAction(forKey: ActionKey.pileGlowShape)
        pileGlowNode.removeAction(forKey: "jar.pileGlow.pulse")
        guard animated, !reduceMotion, !isPaused, pileGlowNode.alpha > 0 else {
            pileGlowNode.removeAction(forKey: ActionKey.pileGlowVisibility)
            pileGlowIsFadingOut = false
            pileGlowNode.alpha = 0
            return
        }
        if pileGlowIsFadingOut,
           pileGlowNode.action(forKey: ActionKey.pileGlowVisibility) != nil { return }
        pileGlowNode.removeAction(forKey: ActionKey.pileGlowVisibility)
        pileGlowIsFadingOut = true
        let fade = SKAction.fadeOut(withDuration: 0.16)
        fade.timingMode = .easeOut
        pileGlowNode.run(fade, withKey: ActionKey.pileGlowVisibility)
    }

    /// Restored gems light immediately. Once a gem moves, both its speed and
    /// its position must remain stable across consecutive physics frames.
    /// `confirmedRest` is the final, nonanimated frame at the idle boundary.
    private func castsPileLight(_ pebble: PebbleNode, confirmedRest: Bool = false) -> Bool {
        guard pebble.hasLanded else { return false }
        let id = pebble.descriptor.id
        var isSlow = pebble.position.x.isFinite && pebble.position.y.isFinite
        if let velocity = pebble.physicsBody?.velocity,
           !velocity.dx.isFinite || !velocity.dy.isFinite
                || hypot(velocity.dx, velocity.dy) > Self.pileProfileRestingSpeed {
            isSlow = false
        }
        guard isSlow else {
            movingPileLightIDs.insert(id)
            pileLightRestObservations.removeValue(forKey: id)
            return false
        }
        if confirmedRest {
            movingPileLightIDs.remove(id)
            pileLightRestObservations.removeValue(forKey: id)
            return true
        }
        guard movingPileLightIDs.contains(id) else { return true }
        let now = lastSceneUpdateTime
        guard var observation = pileLightRestObservations[id],
              now >= observation.lastObservedAt,
              now - observation.lastObservedAt <= Self.steppingGap,
              hypot(pebble.position.x - observation.anchor.x,
                    pebble.position.y - observation.anchor.y) <= Self.pileLightRestDisplacement
        else {
            pileLightRestObservations[id] = PileLightRestObservation(
                anchor: pebble.position, since: now, lastObservedAt: now
            )
            return false
        }
        observation.lastObservedAt = now
        pileLightRestObservations[id] = observation
        guard now - observation.since >= Self.pileLightRestDelay else { return false }
        movingPileLightIDs.remove(id)
        pileLightRestObservations.removeValue(forKey: id)
        return true
    }

    /// The pile light's rectangle for resting bodies spanning `bodies`:
    /// 1.3 × their width (at least 96 pt, at most 0.9 × the jar width),
    /// 1.8 × their height (at least 64 pt, at most 0.45 of the interior and
    /// 0.75 of its own width), seated on the floor with its centre no higher
    /// than the gem bed's top + 40 pt. F3: a pile resting against a wall or
    /// the cap (`seatedOnFloor` false: held sideways or upside down) keeps
    /// the light on its bodies instead, inside the interior; the gem bed
    /// itself stays on the floor.
    nonisolated static func pileLightFrame(
        bodies: CGRect,
        jar: CGRect,
        interior: CGRect,
        bedTop: CGFloat,
        seatedOnFloor: Bool = true
    ) -> CGRect {
        let width = min(max(96, bodies.width * 1.3), jar.width * 0.9)
        let height = min(
            max(64, bodies.height * 1.8),
            width * 0.75,
            interior.height * 0.45
        )
        let floorY = interior.minY
        let centerY = seatedOnFloor
            ? min(
                max(bodies.midY, floorY + height * 0.22),
                max(bedTop, floorY) + 40,
                floorY + height * 0.5
            )
            : min(max(bodies.midY, floorY + height * 0.5), interior.maxY - height * 0.5)
        let centerX = min(max(bodies.midX, jar.minX + width / 2), jar.maxX - width / 2)
        return CGRect(x: centerX - width / 2, y: centerY - height / 2, width: width, height: height)
    }

    private func publishSettledPileTop() {
        let count = Self.pileProfileBinCount
        guard size.width > 0 else { return }
        let binWidth = size.width / CGFloat(count)
        var profile = [CGFloat](repeating: 0, count: count)
        var bodies: [JarHUDScrimPolicy.Body] = []
        for pebble in livePebbles where !pebble.isRemovedForBake {
            if let velocity = pebble.physicsBody?.velocity,
               hypot(velocity.dx, velocity.dy) > Self.pileProfileRestingSpeed {
                continue
            }
            // A body flung out of range (or a non-finite position) must
            // never trap the Int conversion below.
            guard pebble.position.x.isFinite, pebble.position.y.isFinite else { continue }
            let top = min(max(0, pebble.position.y + pebble.radius), size.height)
            let left = min(max(pebble.position.x - pebble.radius, 0), size.width)
            let right = min(max(pebble.position.x + pebble.radius, 0), size.width)
            bodies.append(JarHUDScrimPolicy.Body(
                center: CGPoint(x: pebble.position.x.rounded(), y: pebble.position.y.rounded()),
                radius: pebble.radius.rounded(.up)
            ))
            let first = max(0, Int(left / binWidth))
            let last = min(count - 1, Int(right / binWidth))
            guard first <= last else { continue }
            for bin in first ... last {
                profile[bin] = max(profile[bin], (top / 4).rounded(.up) * 4)
            }
        }
        // Set before the published values, which SwiftUI reads it with.
        settledPileStandsUpright = JarGravityMapping.standsUpright(pileGravityVector)
        if profile != settledPileProfile { settledPileProfile = profile }
        if bodies != settledPileBodies { settledPileBodies = bodies }
    }

    /// Bakes gem bed textures off the main thread (tests may bake inline).
    var bakesGemBedInBackground = true
    /// A background bed bake is running (tests wait for it).
    private(set) var isGemBedBaking = false
    private var gemBedBakeGeneration: UInt64 = 0

    /// Re-bakes (or reuses) the gem bed texture for the current lifetime
    /// state and jar size. Depends on `gemBed`, the interior rect and the
    /// display scale only. A cached texture shows at once; a new one bakes
    /// on a utility queue while the previous bed stays on screen, and the
    /// texture, size and position change together when it is ready.
    private func refreshGemBed() {
        gemBedBakeGeneration &+= 1
        guard size.width > .zero, size.height > .zero,
              let state = gemBed, state.isVisible
        else {
            isGemBedBaking = false
            gemBedNode.isHidden = true
            gemBedNode.texture = nil
            requestRedraw()
            return
        }
        let interior = interiorRect
        let height = state.height(interiorHeight: interior.height)
        guard height >= 2 else {
            isGemBedBaking = false
            gemBedNode.isHidden = true
            gemBedNode.texture = nil
            requestRedraw()
            return
        }
        let width = interior.width.rounded()
        let hexes = state.slotHexes
        let scale = artworkScale
        let install: (SKTexture) -> Void = { [weak self] texture in
            guard let self else { return }
            self.gemBedNode.texture = texture
            self.gemBedNode.size = CGSize(width: width, height: height)
            self.gemBedNode.position = CGPoint(x: interior.midX, y: interior.minY)
            self.gemBedNode.alpha = 1
            self.gemBedNode.isHidden = false
            // The bed may finish baking after the jar has come to rest.
            self.requestRedraw()
        }
        if let cached = GemArtwork.cachedBedTexture(width: width, height: height, slotHexes: hexes, scale: scale) {
            isGemBedBaking = false
            install(cached)
            return
        }
        guard bakesGemBedInBackground else {
            isGemBedBaking = false
            install(GemArtwork.bedTexture(width: width, height: height, slotHexes: hexes, scale: scale))
            return
        }
        isGemBedBaking = true
        let generation = gemBedBakeGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let texture = GemArtwork.bedTexture(width: width, height: height, slotHexes: hexes, scale: scale)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.gemBedBakeGeneration == generation else { return }
                    self.isGemBedBaking = false
                    install(texture)
                }
            }
        }
    }

    /// Landing light: 6–8 soft sparks from the shared glint texture (3–4,
    /// shorter and closer at 控えめ), at most `maximumEventLightSprites`
    /// alive at once, plus a brief pile-light swell. Reduce Motion never
    /// spawns them.
    private func spawnLandingLight(at point: CGPoint, pebble: PebbleNode) {
        guard !reduceMotion, Self.allowsAmbientSparkle else { return }
        pebble.playLandingPulse()
        let beat = effects.landing
        let tint = GemTone(hex: pebble.descriptor.colorHex, muted: !pebble.descriptor.isMeasured, glass: false)
            .glintUIColor
        let count = beat.sparkCount(standard: 6 + Int(pebble.descriptor.id.presentationHash % 3))
        for index in 0 ..< count where eventLightCount < Constants.Jar.maximumEventLightSprites {
            let spark = SKSpriteNode(
                texture: index.isMultiple(of: 3) ? GemArtwork.glintTexture : GemArtwork.haloTexture,
                size: CGSize(width: 7, height: 7)
            )
            spark.name = "drop.light"
            spark.color = tint
            spark.colorBlendFactor = 1
            spark.blendMode = .add
            lightEdgeFade.apply(to: spark)
            spark.position = CGPoint(x: point.x, y: point.y + pebble.radius * 0.2)
            spark.zPosition = JarZPosition.effect
            worldNode.addChild(spark)
            eventLightCount += 1
            let angle = CGFloat.pi * (0.15 + 0.7 * CGFloat(index) / CGFloat(max(count - 1, 1)))
            let distance = pebble.radius * (1.3 + CGFloat(index % 3) * 0.45) * beat.particleReach
            let lifetime: TimeInterval = 0.52 * beat.particleLifetimeScale
            let move = SKAction.moveBy(x: cos(angle) * distance, y: sin(angle) * distance, duration: lifetime)
            move.timingMode = .easeOut
            spark.run(.sequence([
                .group([move, .fadeOut(withDuration: lifetime), .scale(to: 0.4, duration: lifetime)]),
                .run { [weak self] in self?.eventLightCount -= 1 },
                .removeFromParent()
            ]))
        }
        guard pileGlowBaseAlpha > 0,
              pileGlowNode.action(forKey: ActionKey.pileGlowVisibility) == nil else { return }
        let swell = SKAction.sequence([
            .fadeAlpha(to: min(1, pileGlowBaseAlpha * beat.pileSwell), duration: beat.pileSwellRise),
            .fadeAlpha(to: pileGlowBaseAlpha, duration: beat.pileSwellFall)
        ])
        pileGlowNode.run(swell, withKey: "jar.pileGlow.pulse")
    }

    /// Fusion finale by rung (`JarEffectsIntensity.fusion`). 標準: A0 only
    /// fades in (200 ms); A1+ adds a white flash (2.2R, 160 ms), a shock
    /// ring (1R → 3R, 420 ms) and a spring birth (0.6 → 1.08 → 1.0,
    /// 380 ms); A2+ adds twelve shards. 控えめ: a 120 ms fade, a fainter
    /// 100 ms flash, a 1R → 2.2R ring in 260 ms, a 0.85 → 1.0 birth with
    /// no overshoot and no shards. Reduce Motion shows a static ring for
    /// 600 ms and no motion on the stone.
    private func presentFusionFinale(for node: PebbleNode) {
        let tier = GemCutLadder.aggregateTier(grams: node.descriptor.grams)
        let point = node.position
        let rest = node.jarScale
        if reduceMotion {
            node.setScale(rest)
            node.alpha = 1
            guard tier >= 1 else { return }
            let ring = makeFusionRing(at: point, radius: node.radius)
            ring.setScale(2)
            ring.alpha = 0.55
            ring.run(.sequence([.wait(forDuration: 0.6), .removeFromParent()]))
            return
        }
        let beat = effects.fusion
        guard tier >= 1, Self.allowsAmbientSparkle else {
            node.setScale(rest)
            node.alpha = 0
            node.run(.fadeIn(withDuration: beat.fadeIn))
            return
        }
        node.alpha = 1
        node.setScale(beat.birthStart * rest)
        let grow = SKAction.scale(to: beat.birthOvershoot * rest, duration: beat.birthGrow)
        grow.timingMode = .easeOut
        if beat.birthSettle > 0 {
            let settle = SKAction.scale(to: rest, duration: beat.birthSettle)
            settle.timingMode = .easeInEaseOut
            node.run(.sequence([grow, settle]), withKey: PebbleNode.birthActionKey)
        } else {
            node.run(grow, withKey: PebbleNode.birthActionKey)
        }

        let flash = SKSpriteNode(
            texture: GemArtwork.haloTexture,
            size: CGSize(width: node.radius * 4.4, height: node.radius * 4.4)
        )
        flash.name = "drop.fusionFlash"
        flash.color = .white
        flash.colorBlendFactor = 1
        flash.blendMode = .add
        lightEdgeFade.apply(to: flash)
        flash.alpha = beat.flashAlpha
        flash.position = point
        flash.zPosition = JarZPosition.effect
        worldNode.addChild(flash)
        flash.run(.sequence([.fadeOut(withDuration: beat.flashDuration), .removeFromParent()]))

        let ring = makeFusionRing(at: point, radius: node.radius)
        let expand = SKAction.scale(to: beat.ringScale, duration: beat.ringDuration)
        expand.timingMode = .easeOut
        ring.run(.sequence([.group([expand, .fadeOut(withDuration: beat.ringDuration)]), .removeFromParent()]))
        presentFusionAfterglow(on: node)

        guard tier >= 2, beat.shardCount > 0 else { return }
        let tint = GemTone(hex: node.descriptor.colorHex, muted: false, glass: false).glintUIColor
        for index in 0 ..< beat.shardCount where eventLightCount < Constants.Jar.maximumEventLightSprites {
            let shard = SKSpriteNode(texture: GemArtwork.glintTexture, size: CGSize(width: 8, height: 8))
            shard.name = "drop.fusionShard"
            shard.color = tint
            shard.colorBlendFactor = 1
            shard.blendMode = .add
            lightEdgeFade.apply(to: shard)
            shard.position = point
            shard.zPosition = JarZPosition.effect
            worldNode.addChild(shard)
            eventLightCount += 1
            let angle = CGFloat(index) / CGFloat(beat.shardCount) * .pi * 2
            let distance = node.radius * 2.6
            let move = SKAction.moveBy(x: cos(angle) * distance, y: sin(angle) * distance, duration: beat.shardLifetime)
            move.timingMode = .easeOut
            shard.run(.sequence([
                .group([move, .fadeOut(withDuration: beat.shardLifetime)]),
                .run { [weak self] in self?.eventLightCount -= 1 },
                .removeFromParent()
            ]))
        }
    }

    /// After the flash (round 12): the new crystal keeps a warm afterglow
    /// for 1.2 s and three glints open and close on its crown one after
    /// another (two at 控えめ), so ten gems becoming one reads as a gain,
    /// not as a jar that emptied. Children of the crystal: they ride its
    /// birth bounce and leave with it.
    private func presentFusionAfterglow(on node: PebbleNode) {
        let radius = node.localRadius
        let tint = GemTone(hex: node.descriptor.colorHex, muted: false, glass: false).glintUIColor
        let glow = SKSpriteNode(texture: GemArtwork.haloTexture, size: CGSize(width: radius * 3.4, height: radius * 3.4))
        glow.name = "drop.fusionAfterglow"
        glow.color = tint
        glow.colorBlendFactor = 1
        glow.blendMode = .add
        lightEdgeFade.apply(to: glow)
        glow.alpha = 0
        glow.zPosition = 2
        node.addChild(glow)
        let peak = 0.55 * effects.haloScale
        glow.run(.sequence([
            .fadeAlpha(to: peak, duration: 0.15),
            .wait(forDuration: 0.5),
            .fadeOut(withDuration: 0.55),
            .removeFromParent()
        ]))
        let spots: [CGPoint] = [
            CGPoint(x: -0.38, y: 0.42), CGPoint(x: 0.44, y: 0.12), CGPoint(x: -0.06, y: -0.36)
        ]
        let count = effects == .subtle ? 2 : 3
        for (index, spot) in spots.prefix(count).enumerated() {
            let glint = SKSpriteNode(texture: GemArtwork.glintTexture, size: CGSize(width: radius * 0.7, height: radius * 0.7))
            glint.name = "drop.fusionGlint"
            glint.color = .white
            glint.colorBlendFactor = 1
            glint.blendMode = .add
            lightEdgeFade.apply(to: glint)
            glint.position = CGPoint(x: spot.x * radius, y: spot.y * radius)
            glint.zPosition = 3
            glint.setScale(0)
            node.addChild(glint)
            let open = SKAction.scale(to: 1, duration: 0.16)
            open.timingMode = .easeOut
            let close = SKAction.scale(to: 0, duration: 0.3)
            close.timingMode = .easeIn
            glint.run(.sequence([
                .wait(forDuration: 0.12 + Double(index) * 0.26),
                open,
                .wait(forDuration: 0.12),
                close,
                .removeFromParent()
            ]))
        }
    }

    private func makeFusionRing(at point: CGPoint, radius: CGFloat) -> SKSpriteNode {
        let ring = SKSpriteNode(
            texture: GemArtwork.ringTexture,
            size: CGSize(width: radius * 2, height: radius * 2)
        )
        ring.name = "drop.fusionRing"
        ring.color = JarPalette.color(hex: "#FFE3B0")
        ring.colorBlendFactor = 1
        ring.blendMode = .add
        lightEdgeFade.apply(to: ring)
        ring.position = point
        ring.zPosition = JarZPosition.effect
        worldNode.addChild(ring)
        return ring
    }

    private func updateRareTwinkles() {
        guard effects.allowsSpontaneousTwinkle, rareRewardMode.usesEnhancedPresentation else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastTwinkleUptime >= Constants.Jar.rareTwinkleInterval else { return }
        lastTwinkleUptime = now
        for pebble in livePebbles {
            let probability: Double
            let mark: String
            let color: UIColor
            switch presentationKind(for: pebble.descriptor) {
            case .normal:
                continue
            case .gold:
                probability = Constants.Jar.goldTwinkleProbability
                mark = "✦"
                color = JarPalette.goldHighlight
            case .prism:
                probability = Constants.Jar.prismTwinkleProbability
                mark = "◇"
                color = .white
            }
            guard Double.random(in: 0 ... 1) < probability else { continue }
            let star = SKLabelNode(fontNamed: "HiraginoSans-W6")
            star.name = "ambient.twinkle"
            star.text = mark
            star.fontSize = pebble.radius * Constants.Jar.twinkleFontScale
            star.fontColor = color
            star.position = pebble.position
            star.zPosition = JarZPosition.effect
            worldNode.addChild(star)
            star.run(
                .sequence([
                    .group([
                        .moveBy(x: 0, y: pebble.radius, duration: Constants.Jar.goldPreDropDuration),
                        .fadeOut(withDuration: Constants.Jar.goldPreDropDuration),
                        .scale(
                            to: Constants.Jar.twinkleFinalScale,
                            duration: Constants.Jar.goldPreDropDuration
                        )
                    ]),
                    .removeFromParent()
                ])
            )
        }
    }

    private func updateIdlePause(
        currentTime: TimeInterval,
        uptime: TimeInterval
    ) {
        // A failed aggregate may leave persisted-but-not-yet-rendered drops in
        // the queue. Let the visible chamber settle and pause while the explicit
        // retry UI is waiting instead of burning frames forever.
        guard (dropQueue.isEmpty || !suspendedAggregateIDs.isEmpty),
              !isBakeInProgress
        else {
            interactionMotionWindow = nil
            resetIdleObservation()
            return
        }

        // A landed receipt still has one frame transaction left. Even the
        // hard stop for a tap or shake must let its projection finish.
        guard pendingTimeAbsorptions.isEmpty else {
            resetIdleObservation()
            return
        }
        if let interactionMotionWindow,
           interactionMotionWindow.mustStop(at: uptime) {
            // A scale transition in flight (at most 0.5 s) finishes first:
            // freezing it would snap growing neighbours to full size while
            // they still overlap.
            if isJarScaleTransitionInFlight { return }
            if livePebbles.allSatisfy(\.hasLanded) {
                pauseSettledSimulation()
                return
            }
            // A newly earned gem can already be in the scene while its first
            // landing callback is still pending. Never freeze that semantic
            // transaction in mid-air; retire only the interaction deadline and
            // hand it back to the ordinary landing/idle lifecycle.
            self.interactionMotionWindow = nil
        }
        guard let started = idleSampleStartedAt else {
            idleSampleStartedAt = currentTime
            livePebbles.forEach { $0.rememberObservedPosition() }
            return
        }
        guard currentTime - started >= Constants.Jar.idleWindow else { return }

        if let interactionMotionWindow,
           !interactionMotionWindow.canSettle(at: uptime) {
            return
        }

        // The old sum made a full jar progressively harder to settle: tiny
        // harmless movement from 128 gems could outweigh a quiet single-gem
        // jar. The maximum per-body displacement is independent of body count.
        let movement = livePebbles.reduce(CGFloat.zero) { maximum, pebble in
            max(maximum, hypot(
                pebble.position.x - pebble.lastObservedPosition.x,
                pebble.position.y - pebble.lastObservedPosition.y
            ))
        }
        if movement < Constants.Jar.idleMovementThreshold, !isJarScaleTransitionInFlight {
            pauseSettledSimulation()
        } else {
            let isSettlingInteraction = interactionMotionWindow != nil
            livePebbles.forEach { pebble in
                pebble.rememberObservedPosition()
                // A calm re-settle (Reduce Motion) keeps its pile calm.
                if takesCalmResettle(pebble) {
                    applyCalmResettle(to: pebble)
                    return
                }
                pebble.physicsBody?.linearDamping = isSettlingInteraction
                    ? Constants.Jar.interactionSettlingDamping
                    : Constants.Jar.linearDamping
                pebble.physicsBody?.angularDamping = isSettlingInteraction
                    ? Constants.Jar.interactionSettlingDamping
                    : Constants.Jar.angularDamping
            }
            idleSampleStartedAt = currentTime
        }
    }

#if DEBUG
    /// Deterministic clock seam for regression tests. Release builds can only
    /// advance this state from SpriteKit's render loop.
    func evaluateInteractionMotionForTesting(
        currentTime: TimeInterval,
        uptime: TimeInterval
    ) {
        updateIdlePause(currentTime: currentTime, uptime: uptime)
    }

    /// When the open interaction window stops the physics at the latest
    /// (`interactionClock` time), or nil without one.
    var interactionHardStopForTesting: TimeInterval? {
        interactionMotionWindow?.hardStopAt
    }
#endif

    /// Whether any live body is still easing to a new jar scale.
    private var isJarScaleTransitionInFlight: Bool {
        livePebbles.contains(where: \.isTransitioningJarScale)
    }

    /// Freezes only presentation physics. Study records, aggregate membership,
    /// mass, and cloud state live outside SpriteKit and are never touched.
    private func pauseSettledSimulation() {
        // A frozen jar never keeps a half-scaled body. The idle and hard
        // stops wait for a transition, so one is cut short only by an
        // explicit pause; its bodies are then put back inside the walls at
        // once (the scheduled rescue would not run until the next wake).
        let cutShort = isJarScaleTransitionInFlight
        livePebbles.forEach { $0.finishJarScaleTransition() }
        if cutShort {
            removeAction(forKey: "jar.scale.rescue")
            rescuePebblesInsideWalls()
        }
        finishActiveTapMotion(forceReturn: false)
        transientMotionGate.invalidate()
        interactionMotionWindow = nil
        interactionCollisionBudget.cancel()
        livePebbles.forEach { pebble in
            guard let body = pebble.physicsBody else { return }
            body.velocity = .zero
            body.angularVelocity = .zero
            body.linearDamping = Constants.Jar.restingDamping
            body.angularDamping = Constants.Jar.restingDamping
            body.usesPreciseCollisionDetection = false
            body.isResting = true
        }
        // The light enters the idle state exactly where the tilt is, so the
        // idle gate's small residual can only come from later samples.
        updateOpticalTilt(horizontal: appliedLightHorizontal)
        // Never freeze a half-lit flare: settle every star to its resting
        // (or tilt-lit) value before the frame stops.
        livePebbles.forEach {
            $0.settleGemTwinkle()
            $0.updatePresentationLighting(horizontal: opticalTiltFraction)
        }
        refreshPileLight(animated: false)
        publishSettledPileTop()
        // A settled pile over the core or the HUD steps down first: the jar
        // stays awake for the 0.5 s transition and settles anew after it.
        if enforcePileClearances() { return }
        // F3: the pose this pile settled under: the slow pose average
        // (review S1), not the reading at this instant, so a pile that
        // stops in the middle of a hand's sway records the sway's centre,
        // and the sway does not wake it again. A turn away from it wakes
        // the jar again (`setGravityReading`, `JarIdleTiltFilter`). A
        // deliberate turn (past 15°) the pile has not followed yet reopened
        // the interaction window (`followTurn`), so the stop rarely comes
        // before the pile has had its settle time under that pose; one
        // that `Refollow` declined, or a smaller turn late in a window, may
        // leave the pile partly moved, as any tilt did before F3 — the
        // average then still moves on toward the new pose and wakes it.
        settledReading = poseReading ?? appliedReading ?? .flat
        settledGravityVector = appliedGravityVector
        refollow = JarGravityMapping.Refollow(wakePose: settledReading)
        // The settled gravity decides whether this pile rests on the floor.
        awakePileLeftTheFloor = false
        // The frozen frame shows the glass whole, never mid-fade.
        finishGlassCrossfade()
        refreshLidPresentation(animated: false)
        if !isIdlePaused {
            isIdlePaused = true
            onIdlePauseChanged?(true)
        }
        isPaused = true
        // The settled frame is drawn, then the render loop stops (jar-01)
        // and device motion drops to its idle rate.
        requestRedraw()
    }

    /// Prepares a deterministic, transparent-safe frame for `JarSnapshotter`:
    /// flares settle, and additive light is drawn as ordinary alpha blending
    /// (additive colour over a clear texture would be lost or saturated when
    /// the PNG is un-premultiplied). Returns the restore closure.
    func prepareForSnapshot() -> () -> Void {
        settleGlassForCapture()
        refreshLidPresentation(animated: false)
        let pebbles = allPebbleNodes
        pebbles.forEach {
            $0.settleGemTwinkle()
            $0.updatePresentationLighting(horizontal: 0)
            $0.setSnapshotBlending(true)
        }
        // Each light keeps its own original mode for the restore, so a
        // light that is not additive today is never forced to `.add`.
        // Alpha-blended colour over a clear texture reads much stronger
        // than the same light added to the dark jar, so the broad floor and
        // pile lights are halved for the capture (no pink haze).
        let sceneLights = [floorGlowNode, pileGlowNode, glassHighlightNode].map { ($0, $0.blendMode, $0.alpha) }
        sceneLights.forEach { $0.0.blendMode = .alpha }
        applyGlassHighlightBlendMode()
        floorGlowNode.alpha *= 0.5
        pileGlowNode.alpha *= 0.45
        // The capture's texture is the bottle's rectangle, not the view:
        // the edge fade would dim the bottle's own edge there.
        let fadeWasSuspended = lightEdgeFade.isSuspended
        lightEdgeFade.isSuspended = true
        return { [weak self] in
            self?.lightEdgeFade.isSuspended = fadeWasSuspended
            pebbles.forEach {
                $0.setSnapshotBlending(false)
                $0.updatePresentationLighting(horizontal: self?.opticalTiltFraction ?? 0)
            }
            sceneLights.forEach {
                $0.0.blendMode = $0.1
                $0.0.alpha = $0.2
            }
            self?.applyGlassHighlightBlendMode()
            // A resting jar's render loop is stopped: show the restored
            // (settled) frame, so the screen never lags the scene.
            self?.requestRedraw()
        }
    }

    private func resetIdleObservation() {
        idleSampleStartedAt = nil
        livePebbles.forEach {
            // A calm re-settle (Reduce Motion) keeps its pile calm through
            // a landing or a content change inside its window.
            if takesCalmResettle($0) {
                applyCalmResettle(to: $0)
            } else {
                $0.physicsBody?.linearDamping = Constants.Jar.linearDamping
                $0.physicsBody?.angularDamping = Constants.Jar.angularDamping
            }
            $0.rememberObservedPosition()
        }
    }

    /// Invalidates SwiftUI only when the live physics chamber transitions to a
    /// different body count, or gains or loses its study gems (they decide
    /// whether device motion runs). `physicalPebbleCount` itself remains
    /// computed from `livePebbles`, avoiding a second, potentially stale
    /// emptiness source.
    private func publishPhysicalContentChangeIfNeeded(force: Bool = false, in snapshot: [PebbleNode]? = nil) {
        let bodies = snapshot ?? livePebbles
        refreshEarlyEffortSpotlightsIfNeeded(in: bodies)
        let count = bodies.count
        let hasStudyGems = containsStudyGems(in: bodies)
        guard force
            || count != lastPublishedPhysicalPebbleCount
            || hasStudyGems != lastPublishedHasStudyGems
        else { return }
        lastPublishedPhysicalPebbleCount = count
        lastPublishedHasStudyGems = hasStudyGems
        physicalContentRevision &+= 1
    }

    /// A 520pt bottle can visually swallow an honest 11.5pt first stone. Keep
    /// one-to-three loose study stones discoverable with a non-colliding aura;
    /// aggregates, achievements and later progress retain their own hierarchy.
    private func refreshEarlyEffortSpotlightsIfNeeded(in pebbles: [PebbleNode]) {
        var nextIDs = Set<UUID>()
        for body in pebbles where body.descriptor.participatesInAggregation {
            guard !body.descriptor.isAggregate, nextIDs.count < 3 else {
                nextIDs.removeAll()
                break
            }
            nextIDs.insert(body.descriptor.id)
        }
        guard nextIDs != earlyEffortSpotlightIDs else { return }
        earlyEffortSpotlightIDs = nextIDs
        pebbles.forEach {
            $0.setEarlyEffortSpotlight(nextIDs.contains($0.descriptor.id))
        }
    }

    private func rescuePebblesInsideWalls() {
        for pebble in livePebbles {
            let horizontalRange = allowedHorizontalRange(
                at: pebble.position.y,
                radius: pebble.radius
            )
            pebble.position.x = min(
                max(pebble.position.x, horizontalRange.lowerBound),
                horizontalRange.upperBound
            )
            let previousY = pebble.position.y
            let upperY = enteringPhases[pebble.descriptor.id]?.isInTheNeck == true
                ? size.height
                : interiorRect.maxY - pebble.radius
            pebble.position.y = min(pebble.position.y, upperY)
            if completionDropTracking?.pebbleID == pebble.descriptor.id {
                // A geometry rescue is layout, not observed physical travel.
                completionDropTracking?.startY += pebble.position.y - previousY
            }
        }
        rescuePebblesBelowFloor()
    }

    private func allowedHorizontalRange(
        at verticalPosition: CGFloat,
        radius: CGFloat
    ) -> ClosedRange<CGFloat> {
        let shoulderTravel = max(neckBaseY - shoulderStartY, 1)
        let shoulderFraction = min(
            max((verticalPosition - shoulderStartY) / shoulderTravel, 0),
            1
        )
        let leftInset = (neckInteriorMinX - interiorRect.minX) * shoulderFraction
        let rightInset = (interiorRect.maxX - neckInteriorMaxX) * shoulderFraction
        let lower = interiorRect.minX + leftInset + radius
        let upper = interiorRect.maxX - rightInset - radius
        if lower <= upper { return lower ... upper }
        let center = interiorRect.midX
        return center ... center
    }

    private func rescuePebblesBelowFloor() {
        for pebble in livePebbles where pebble.position.y - pebble.radius < currentFloorY {
            pebble.position.y = currentFloorY + pebble.radius
            pebble.physicsBody?.velocity.dy = max(pebble.physicsBody?.velocity.dy ?? .zero, .zero)
        }
    }
}

/// Wall-clock policy for a deliberate physics interaction. SpriteKit's scene
/// time stops while paused, so monotonic uptime keeps the maximum duration
/// truthful across frame drops without scheduling stale callbacks.
struct JarInteractionMotionWindow: Equatable {
    let openedAt: TimeInterval
    let settleAt: TimeInterval
    let hardStopAt: TimeInterval

    init(
        openedAt: TimeInterval,
        settleDelay: TimeInterval = Constants.Jar.idleWindow,
        hardStopDelay: TimeInterval = Constants.Jar.interactionHardStopDelay
    ) {
        let safeOpenedAt = openedAt.isFinite ? openedAt : 0
        let safeSettleDelay = settleDelay.isFinite ? max(0, settleDelay) : 0
        let safeHardStopDelay = hardStopDelay.isFinite
            ? max(safeSettleDelay, hardStopDelay)
            : safeSettleDelay
        self.openedAt = safeOpenedAt
        settleAt = safeOpenedAt + safeSettleDelay
        hardStopAt = safeOpenedAt + safeHardStopDelay
    }

    func canSettle(at uptime: TimeInterval) -> Bool {
        uptime.isFinite && uptime >= settleAt
    }

    /// The same window, every deadline `gap` seconds later (time the scene
    /// did not step, review B2).
    func shifted(by gap: TimeInterval) -> JarInteractionMotionWindow {
        guard gap.isFinite, gap > 0 else { return self }
        return JarInteractionMotionWindow(
            openedAt: openedAt + gap,
            settleDelay: settleAt - openedAt,
            hardStopDelay: hardStopAt - openedAt
        )
    }

    func mustStop(at uptime: TimeInterval) -> Bool {
        uptime.isFinite && uptime >= hardStopAt
    }
}

/// Invalidates delayed tap work without relying on cancellation timing from
/// `DispatchQueue`. A later interaction or lifecycle cancellation ends the tap
/// generation synchronously before either can mutate body state.
struct JarTransientMotionGate {
    private(set) var generation: UInt64 = 0
    private(set) var isActive = false

    mutating func begin() -> UInt64 {
        generation &+= 1
        isActive = true
        return generation
    }

    mutating func invalidate() {
        isActive = false
        generation &+= 1
    }

    func accepts(_ candidate: UInt64) -> Bool {
        isActive && generation == candidate
    }
}

struct JarTapLaunchPlan: Equatable {
    let targetTravel: CGFloat
    let verticalVelocity: CGFloat
    let horizontalVelocity: CGFloat
    let returnVelocity: CGFloat
}

/// Radius-aware launch tuning for the directly tapped gem. A normal 23-point
/// gem targets about 69 points of travel (three diameters), while larger
/// aggregate gems are capped so their visual weight remains believable and a
/// single interaction cannot cross most of the bottle.
enum JarTapLaunchPolicy {
    static let targetDiameterMultiplier: CGFloat = 3
    static let maximumTargetTravel: CGFloat = 96
    static let maximumVerticalVelocity: CGFloat = 320
    static let maximumHorizontalVelocity: CGFloat = 160
    static let flightDuration: TimeInterval = 0.38

    private static let minimumStrengthScale: CGFloat = 0.82
    // Calibrated against SpriteKit's real floor-contact solver rather than a
    // frictionless ballistic equation. The extra launch energy is bounded by
    // the explicit component ceilings below.
    private static let horizontalTravelFraction: CGFloat = 0.80
    private static let estimatedVelocityRetention: CGFloat = 0.58

    static func plan(
        radius proposedRadius: CGFloat,
        strength proposedStrength: CGFloat,
        upwardRoom proposedUpwardRoom: CGFloat
    ) -> JarTapLaunchPlan {
        let radius = proposedRadius.isFinite ? max(0, proposedRadius) : 0
        let strength = proposedStrength.isFinite
            ? min(max(proposedStrength, 0), 1)
            : 0
        let upwardRoom = proposedUpwardRoom.isFinite
            ? max(0, proposedUpwardRoom)
            : 0
        let nominalTravel = min(
            radius * 2 * targetDiameterMultiplier,
            maximumTargetTravel
        )
        let strengthScale = minimumStrengthScale
            + (1 - minimumStrengthScale) * strength
        let targetTravel = min(nominalTravel * strengthScale, upwardRoom)
        let safeDuration = max(CGFloat(flightDuration), 0.001)
        let verticalVelocity = min(
            maximumVerticalVelocity,
            targetTravel / (safeDuration * estimatedVelocityRetention)
        )
        let horizontalVelocity = min(
            maximumHorizontalVelocity,
            nominalTravel * strengthScale
                * horizontalTravelFraction / safeDuration
        )
        let returnVelocity = targetTravel > 0
            ? max(130, verticalVelocity * 0.92)
            : 0
        return JarTapLaunchPlan(
            targetTravel: targetTravel,
            verticalVelocity: verticalVelocity,
            horizontalVelocity: horizontalVelocity,
            returnVelocity: returnVelocity
        )
    }
}

/// F3: the axes a jar gesture throws along. `up` points straight against
/// the applied gravity (`JarGravityMapping.launchDirection`), `across` a
/// quarter turn clockwise from it. Components are (across, up): for an
/// upright phone exactly the screen's (x, y), so taps and shakes are
/// unchanged there; held sideways or upside down they turn with gravity.
struct JarGestureFrame: Equatable {
    let up: CGVector
    let across: CGVector

    init(gravity: CGVector) {
        up = JarGravityMapping.launchDirection(for: gravity)
        across = CGVector(dx: up.dy, dy: -up.dx)
    }

    /// `vector`'s components along (across, up).
    func components(of vector: CGVector) -> CGVector {
        CGVector(
            dx: vector.dx * across.dx + vector.dy * across.dy,
            dy: vector.dx * up.dx + vector.dy * up.dy
        )
    }

    /// The scene vector with `components` along (across, up).
    func vector(from components: CGVector) -> CGVector {
        CGVector(
            dx: across.dx * components.dx + up.dx * components.dy,
            dy: across.dy * components.dx + up.dy * components.dy
        )
    }
}

/// Converts the same physical impulse to a mass-aware velocity change, then
/// applies an explicit component-wise ceiling. This keeps tiny bodies stable
/// without flattening the slower response of a larger aggregate. The scene
/// applies it in the gravity frame (`JarGestureFrame`): the horizontal
/// ceiling across gravity, the vertical one along it.
enum JarShakeVelocityPolicy {
    static func velocity(
        current: CGVector,
        impulse: CGVector,
        mass: CGFloat,
        maximumHorizontalVelocity: CGFloat = Constants.Jar.shakeMaximumHorizontalVelocity,
        maximumVerticalVelocity: CGFloat = Constants.Jar.shakeMaximumVerticalVelocity
    ) -> CGVector {
        let horizontalLimit = max(0, maximumHorizontalVelocity.isFinite
            ? maximumHorizontalVelocity
            : 0)
        let verticalLimit = max(0, maximumVerticalVelocity.isFinite
            ? maximumVerticalVelocity
            : 0)
        let currentDX = current.dx.isFinite ? current.dx : 0
        let currentDY = current.dy.isFinite ? current.dy : 0
        guard impulse.dx.isFinite,
              impulse.dy.isFinite,
              mass.isFinite,
              mass > 0
        else {
            return CGVector(
                dx: min(max(currentDX, -horizontalLimit), horizontalLimit),
                dy: min(max(currentDY, -verticalLimit), verticalLimit)
            )
        }
        return CGVector(
            dx: min(max(currentDX + impulse.dx / mass, -horizontalLimit), horizontalLimit),
            dy: min(max(currentDY + impulse.dy / mass, -verticalLimit), verticalLimit)
        )
    }
}

/// A deterministic monotonic-time gate shared by pointer and accessibility
/// nudge entry points, preventing key repeat or gesture duplication from
/// stacking an unbounded series of impulses.
struct JarGestureRateLimiter {
    private(set) var lastAcceptedUptime = -Double.greatestFiniteMagnitude

    mutating func accepts(uptime: TimeInterval, cooldown: TimeInterval) -> Bool {
        guard uptime.isFinite, cooldown.isFinite else { return false }
        let safeCooldown = max(0, cooldown)
        guard uptime >= lastAcceptedUptime,
              uptime - lastAcceptedUptime >= safeCooldown
        else { return false }
        lastAcceptedUptime = uptime
        return true
    }
}

struct JarInteractionCollisionDecision: Equatable {
    let playSound: Bool
    let playHaptic: Bool
}

/// Follow-up collisions are feedback from one explicit gesture, not a general
/// microphone for a constantly settling physics world. Each gesture opens one
/// short window with independent sound and haptic budgets.
struct JarInteractionCollisionBudget {
    private(set) var opensAtUptime = Double.greatestFiniteMagnitude
    private(set) var closesAtUptime = -Double.greatestFiniteMagnitude
    private(set) var remainingSounds = 0
    private(set) var remainingHaptics = 0

    mutating func begin(
        uptime: TimeInterval,
        muteDuration: TimeInterval,
        followUpDuration: TimeInterval,
        soundLimit: Int,
        hapticLimit: Int
    ) {
        guard uptime.isFinite,
              muteDuration.isFinite,
              followUpDuration.isFinite
        else {
            cancel()
            return
        }
        opensAtUptime = uptime + max(0, muteDuration)
        closesAtUptime = uptime + max(0, followUpDuration)
        remainingSounds = max(0, soundLimit)
        remainingHaptics = max(0, hapticLimit)
    }

    mutating func cancel() {
        opensAtUptime = Double.greatestFiniteMagnitude
        closesAtUptime = -Double.greatestFiniteMagnitude
        remainingSounds = 0
        remainingHaptics = 0
    }

    func isOpen(uptime: TimeInterval) -> Bool {
        uptime.isFinite
            && uptime >= opensAtUptime
            && uptime <= closesAtUptime
            && (remainingSounds > 0 || remainingHaptics > 0)
    }

    mutating func consume(
        uptime: TimeInterval,
        soundReady: Bool,
        hapticReady: Bool
    ) -> JarInteractionCollisionDecision {
        guard isOpen(uptime: uptime) else {
            return JarInteractionCollisionDecision(playSound: false, playHaptic: false)
        }
        let playSound = soundReady && remainingSounds > 0
        let playHaptic = hapticReady && remainingHaptics > 0
        if playSound { remainingSounds -= 1 }
        if playHaptic { remainingHaptics -= 1 }
        return JarInteractionCollisionDecision(
            playSound: playSound,
            playHaptic: playHaptic
        )
    }
}

/// Rejects callbacks from a stopped or superseded Core Motion run. Gem physics
/// accepts both tilt and shake input regardless of decorative motion preferences.
struct JarMotionUpdateGate {
    private(set) var generation: UInt64 = 0
    private(set) var isActive = false

    mutating func begin() -> UInt64 {
        generation &+= 1
        isActive = true
        return generation
    }

    mutating func invalidate() {
        isActive = false
        generation &+= 1
    }

    func accepts(_ candidate: UInt64) -> Bool {
        isActive && generation == candidate
    }

    func acceptsGravity(_ candidate: UInt64, reduceMotion: Bool) -> Bool {
        accepts(candidate)
    }
}

struct JarShakeEvent: Equatable, Sendable {
    let strength: Double
    let horizontalDirection: Double
}

/// Recognizes a deliberate back-and-forth shake from gravity-free device
/// acceleration. A single bump, ordinary tilt, and the app's own haptic pulse
/// cannot independently satisfy the two opposing peaks plus rearm window.
struct JarShakeDetector {
    private struct Peak {
        let timestamp: TimeInterval
        let magnitude: Double
        let x: Double
        let y: Double
        let z: Double
    }

    private var firstPeak: Peak?
    private var belowRearmSince: TimeInterval?
    private var lastTriggerUptime = -Double.greatestFiniteMagnitude
    private var selfFeedbackIgnoreUntilUptime = -Double.greatestFiniteMagnitude
    /// Unlike detector state, an app-originated haptic can outlive a stop/start
    /// boundary. `reset()` intentionally preserves this monotonic deadline.
    private var externalSuppressUntilUptime = -Double.greatestFiniteMagnitude
    private(set) var isArmed = true

    mutating func reset() {
        firstPeak = nil
        belowRearmSince = nil
        lastTriggerUptime = -Double.greatestFiniteMagnitude
        selfFeedbackIgnoreUntilUptime = -Double.greatestFiniteMagnitude
        isArmed = true
    }

    mutating func suppress(until uptime: TimeInterval) {
        guard uptime.isFinite else { return }
        externalSuppressUntilUptime = max(externalSuppressUntilUptime, uptime)
        // A peak sampled before our own haptic must never pair with a peak
        // sampled after it, even when the advertised pattern is very short.
        firstPeak = nil
        belowRearmSince = nil
    }

    mutating func ingest(
        x: Double,
        y: Double,
        z: Double,
        uptime: TimeInterval
    ) -> JarShakeEvent? {
        guard x.isFinite, y.isFinite, z.isFinite, uptime.isFinite else { return nil }
        let magnitude = sqrt(x * x + y * y + z * z)
        guard magnitude.isFinite else { return nil }
        let ignoreUntilUptime = max(
            selfFeedbackIgnoreUntilUptime,
            externalSuppressUntilUptime
        )

        if magnitude <= Constants.Jar.deviceShakeRearmThreshold {
            if belowRearmSince == nil { belowRearmSince = uptime }
            if let belowRearmSince,
               uptime - belowRearmSince >= Constants.Jar.deviceShakeRearmDuration,
               uptime >= ignoreUntilUptime,
               uptime - lastTriggerUptime >= Constants.Jar.deviceShakeCooldown {
                isArmed = true
                firstPeak = nil
            }
            return nil
        }
        belowRearmSince = nil

        guard isArmed,
              uptime >= ignoreUntilUptime,
              uptime - lastTriggerUptime >= Constants.Jar.deviceShakeCooldown,
              magnitude >= Constants.Jar.deviceShakeThreshold
        else { return nil }

        let current = Peak(
            timestamp: uptime,
            magnitude: magnitude,
            x: x / magnitude,
            y: y / magnitude,
            z: z / magnitude
        )
        guard let firstPeak else {
            self.firstPeak = current
            return nil
        }
        guard uptime >= firstPeak.timestamp else {
            self.firstPeak = current
            return nil
        }
        guard uptime - firstPeak.timestamp <= Constants.Jar.deviceShakeReversalWindow else {
            self.firstPeak = current
            return nil
        }

        let directionDot = firstPeak.x * current.x
            + firstPeak.y * current.y
            + firstPeak.z * current.z
        guard directionDot <= Constants.Jar.deviceShakeReversalDotMaximum else {
            if current.magnitude > firstPeak.magnitude {
                self.firstPeak = current
            }
            return nil
        }

        let strongestMagnitude = max(firstPeak.magnitude, current.magnitude)
        let normalizedStrength = (
            strongestMagnitude - Constants.Jar.deviceShakeThreshold
        ) / max(3.2 - Constants.Jar.deviceShakeThreshold, 0.1)
        let strength = min(max(0.35 + normalizedStrength * 0.65, 0.35), 1)
        let horizontalDelta = current.x - firstPeak.x
        let horizontalDirection = min(max(horizontalDelta, -1), 1)

        self.firstPeak = nil
        isArmed = false
        lastTriggerUptime = uptime
        selfFeedbackIgnoreUntilUptime = uptime + Constants.Jar.deviceShakeHapticGuard
        return JarShakeEvent(
            strength: strength,
            horizontalDirection: horizontalDirection
        )
    }
}

/// Samples device motion for one jar (Docs/GemExperienceDesign.md §7.13).
/// While the jar is awake it runs at the full rate on the main queue and
/// applies every sample, as before. When the jar comes to rest it drops
/// to `JarMotionRate.idleUpdatesPerSecond` on a background queue, where
/// `JarIdleTiltMonitor` keeps the smoothed tilt; only a tilt that would move
/// the drawn light, a turn the resting pile must re-settle for (F3), or a
/// shake peak hops to main, which restores the full rate and the render
/// loop (and, for a turn, the physics through its bounded interaction
/// window). Stopped whenever the jar's owner says so (Home hidden or
/// covered, the app not active, no study gem).
@MainActor
final class JarMotionObserver: ObservableObject {
    private static weak var activeOwner: JarMotionObserver?

    private let source: JarMotionSource
    private weak var scene: JarScene?
    private var updateGate = JarMotionUpdateGate()
    private var shakeDetector = JarShakeDetector()
    private var appliesGravity = true
    private var hapticPlaybackObserver: NSObjectProtocol?
    private let idleMonitor = JarIdleTiltMonitor()
    /// The idle rate is delivered here, off the main thread.
    private let idleQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PomoGem.JarMotion.idle"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }()
    private var demandSubscription: AnyCancellable?
    private var isStarted = false
    /// The rate the sensor runs at now (tests and the Debug frame probe).
    private(set) var rate: JarMotionRate = .stopped {
        didSet {
#if DEBUG && targetEnvironment(simulator)
            JarFrameProbe.shared?.motionRate = rate
#endif
        }
    }

    init(scene: JarScene? = nil, source: JarMotionSource? = nil) {
        self.scene = scene
        self.source = source ?? Self.makeDefaultSource()
        hapticPlaybackObserver = NotificationCenter.default.addObserver(
            forName: HapticPlaybackNotification.willPlay,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let advertisedDuration = (
                notification.userInfo?[HapticPlaybackNotification.durationKey] as? NSNumber
            )?.doubleValue ?? 0
            guard advertisedDuration.isFinite else { return }
            let suppressUntil = ProcessInfo.processInfo.systemUptime
                + max(0, advertisedDuration)
                + Constants.Jar.deviceShakeHapticGuard
            MainActor.assumeIsolated { [weak self] in
                self?.shakeDetector.suppress(until: suppressUntil)
            }
        }
    }

    deinit {
        if let hapticPlaybackObserver {
            NotificationCenter.default.removeObserver(hapticPlaybackObserver)
        }
    }

    private static func makeDefaultSource() -> JarMotionSource {
#if DEBUG && targetEnvironment(simulator)
        if let synthetic = SyntheticJarMotionSource.forCurrentProcess() {
            return synthetic
        }
#endif
        return CoreMotionJarMotionSource()
    }

    func start(scene: JarScene? = nil, appliesGravity: Bool = true) {
        if let scene, scene !== self.scene {
            if isStarted { stop() }
            self.scene = scene
        }
        self.appliesGravity = appliesGravity
        guard let scene = self.scene,
              source.isAvailable
        else { return }
        if let previousOwner = Self.activeOwner, previousOwner !== self {
            previousOwner.stop()
        }
        Self.activeOwner = self
        isStarted = true
        // Reduce Motion may have changed since the idle check was armed.
        idleMonitor.setFollowsTilt(!scene.reduceMotion)
        guard demandSubscription == nil else { return }
        // The subject hands over the current demand at once, then every
        // change, synchronously on the main actor.
        demandSubscription = scene.fullRateMotionDemand
            .removeDuplicates()
            .sink { [weak self] wantsFullRate in
                self?.follow(jarWantsFullRate: wantsFullRate)
            }
    }

    func stop() {
        // Invalidate before stopping/resetting so a delivery already queued by
        // Core Motion cannot overwrite the stable downward gravity afterward.
        updateGate.invalidate()
        idleMonitor.disarm()
        demandSubscription = nil
        isStarted = false
        appliesGravity = false
        source.stop()
        rate = .stopped
        shakeDetector.reset()
        scene?.resetGravity()
        if Self.activeOwner === self {
            Self.activeOwner = nil
        }
    }

    private func follow(jarWantsFullRate: Bool) {
        guard isStarted else { return }
        switch JarMotionRate.resolve(sampling: .tiltAndShake, jarWantsFullRate: jarWantsFullRate) {
        case .full where rate != .full:
            runFullRate()
        case .idle where rate != .idle:
            runIdleRate()
        default:
            break
        }
    }

    /// The awake jar: every sample, on the main queue.
    private func runFullRate() {
        // Set first: the gravity catch-up below can itself raise the jar's
        // demand, which must find the full rate already running.
        rate = .full
        let latestIdleReadings = idleMonitor.disarm()
        let generation = updateGate.begin()
        shakeDetector.reset()
        source.start(
            updatesPerSecond: JarMotionRate.fullUpdatesPerSecond,
            queue: .main
        ) { [weak self] sample in
            // OperationQueue.main is the delivery contract. Consume each sample
            // synchronously so 30 Hz input cannot accumulate as unordered,
            // stale unstructured tasks behind a busy SpriteKit frame.
            MainActor.assumeIsolated {
                self?.ingestFullRate(sample, generation: generation)
            }
        }
        // What the idle check saw last becomes the gravity now, so a jar
        // woken by a tap never starts from a stale tilt, a tilt that woke
        // it moves the light at once, and a turn that woke it re-settles
        // the pile (F3; the scene makes the same check).
        if appliesGravity, let latestIdleReadings {
            scene?.setGravityReading(
                latestIdleReadings.reading,
                smoothing: false,
                pose: latestIdleReadings.poseReading
            )
        }
    }

    /// The resting jar: a few samples a second, checked off the main thread.
    private func runIdleRate() {
        guard let scene else { return }
        rate = .idle
        let generation = updateGate.begin()
        idleMonitor.arm(
            JarIdleTiltFilter(
                reading: scene.appliedReading,
                poseReading: scene.poseReading,
                settledReading: scene.settledReading,
                drawnLight: scene.opticalTiltFraction,
                followsTilt: !scene.reduceMotion
            ),
            generation: generation
        )
        let monitor = idleMonitor
        source.start(
            updatesPerSecond: JarMotionRate.idleUpdatesPerSecond,
            queue: idleQueue
        ) { [weak self] sample in
            // Core Motion's background queue: only the monitor is touched.
            guard let wake = monitor.ingest(sample, generation: generation) else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.handleIdleWake(wake, generation: generation)
                }
            }
        }
    }

    private func handleIdleWake(_ wake: JarIdleWake, generation: UInt64) {
        guard rate == .idle,
              updateGate.accepts(generation),
              let scene
        else { return }
        // The sample that woke the jar starts a gesture: full rate at once.
        // Its smoothed reading is applied there; a tilt that moves the light
        // restarts the render loop and holds the full rate, and a turn from
        // the settled pose wakes the physics (JarScene).
        runFullRate()
        if wake.reason == .shake {
            // The reversal of a shake follows within 0.42 s.
            scene.holdFullRateMotion()
            ingestShake(wake.sample)
        }
        // Nothing to draw after all (the light already follows this tilt):
        // rest again, re-armed around the light on screen.
        if !scene.wantsFullRateMotion {
            runIdleRate()
        }
    }

    private func ingestFullRate(_ sample: JarMotionSample, generation: UInt64) {
        guard let scene,
              updateGate.accepts(generation)
        else { return }
        if appliesGravity,
           updateGate.acceptsGravity(generation, reduceMotion: scene.reduceMotion),
           let reading = sample.gravityReading {
            scene.setGravityReading(reading)
        }
        ingestShake(sample)
    }

    private func ingestShake(_ sample: JarMotionSample) {
        guard let scene,
              let shake = shakeDetector.ingest(
                x: sample.accelerationX,
                y: sample.accelerationY,
                z: sample.accelerationZ,
                uptime: sample.timestamp
              )
        else { return }
        _ = scene.shakePebbles(
            strength: CGFloat(shake.strength),
            horizontal: CGFloat(shake.horizontalDirection)
        )
    }

#if DEBUG
    /// Test seam: whether the idle tilt check is armed.
    var isIdleCheckArmedForTesting: Bool { idleMonitor.isArmed }
#endif
}
