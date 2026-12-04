import Foundation

public enum NavEvent: Sendable {
    case instruction(NavInstructionEvent)
    case progress(NavProgressEvent)
    case offRoute(NavOffRouteEvent)
    case rerouteTriggered(NavRerouteTriggeredEvent)
    case rerouteSuccess(NavRoute)
    /// The new route could not be fetched; the engine asks again on the next off-route fix.
    case rerouteFailed(String, String) // (code, message)
    /// A stop given to `navigate(waypoints:)` was reached.
    case waypointReached(Int, NavPoint)
    case speedLimitExceeded(Double, Double) // (current, limit)
    case cameraWarning(SpeedCamera, Double) // (camera, distance)
    case arrival(NavPoint, Double) // (finalPos, totalDistance)
    case authError(String, String) // (code, message)
    case gpsSignalDegraded(Double) // accuracy
}

public struct NavInstructionEvent: Equatable, Sendable {
    public let stepIndex: Int
    public let instruction: String
    public let streetName: String
    public let maneuverType: Int
    public let exitNumber: Int?
    public let distanceMeters: Double
    public let timeSeconds: Int
    /// 0 = now, 2 = advance/prepare.
    public let priority: Int
    /// `tunnel` or `bridge` when this maneuver leads into one.
    public let envNext: String?
    public let envVariant: String?
    public let lanes: [NavLane]?
    public let laneHint: String?
    /// A second maneuver right after this one, said in the same sentence ("ثم ...").
    public let followUpManeuverType: Int?
    public let followUpExitNumber: Int?
    public let followUpGapMeters: Double?
    public let followUpEnvNext: String?
    public let followUpEnvVariant: String?

    public init(
        stepIndex: Int,
        instruction: String,
        streetName: String = "",
        maneuverType: Int = 0,
        exitNumber: Int? = nil,
        distanceMeters: Double = 0.0,
        timeSeconds: Int = 0,
        priority: Int = 2,
        envNext: String? = nil,
        envVariant: String? = nil,
        lanes: [NavLane]? = nil,
        laneHint: String? = nil,
        followUpManeuverType: Int? = nil,
        followUpExitNumber: Int? = nil,
        followUpGapMeters: Double? = nil,
        followUpEnvNext: String? = nil,
        followUpEnvVariant: String? = nil
    ) {
        self.stepIndex = stepIndex
        self.instruction = instruction
        self.streetName = streetName
        self.maneuverType = maneuverType
        self.exitNumber = exitNumber
        self.distanceMeters = distanceMeters
        self.timeSeconds = timeSeconds
        self.priority = priority
        self.envNext = envNext
        self.envVariant = envVariant
        self.lanes = lanes
        self.laneHint = laneHint
        self.followUpManeuverType = followUpManeuverType
        self.followUpExitNumber = followUpExitNumber
        self.followUpGapMeters = followUpGapMeters
        self.followUpEnvNext = followUpEnvNext
        self.followUpEnvVariant = followUpEnvVariant
    }

    /// The instruction for `step`, optionally chained with `follow`.
    public static func forStep(_ step: NavStep, distanceMeters: Double, timeSeconds: Int, priority: Int,
                               follow: NavStep? = nil, gap: Double? = nil) -> NavInstructionEvent {
        NavInstructionEvent(
            stepIndex: step.index, instruction: step.instruction, streetName: step.streetName,
            maneuverType: step.maneuverType, exitNumber: step.exitNumber, distanceMeters: distanceMeters,
            timeSeconds: timeSeconds, priority: priority, envNext: step.envNext, envVariant: step.envVariant,
            lanes: step.lanes, laneHint: step.laneHint, followUpManeuverType: follow?.maneuverType,
            followUpExitNumber: follow?.exitNumber, followUpGapMeters: gap, followUpEnvNext: follow?.envNext,
            followUpEnvVariant: follow?.envVariant)
    }
}

public struct NavProgressEvent: Equatable, Sendable {
    public let rawPosition: NavPoint
    /// Where to draw the vehicle: on the road when near it, else the raw fix.
    public let snappedPosition: NavPoint
    public let distanceToNextManeuverMeters: Double
    public let remainingDistanceMeters: Double
    public let remainingDurationSeconds: Int
    public let currentSpeedKmh: Double
    public let currentStepIndex: Int
    public let progressFraction: Double
}

public struct NavOffRouteEvent: Equatable, Sendable {
    public let currentPosition: NavPoint
    public let deviationMeters: Double
    public let offRouteDurationSeconds: Int
}

public struct NavRerouteTriggeredEvent: Equatable, Sendable {
    public let deviationPoint: NavPoint
    public let reason: String
}

/// Speed-based instruction timing, the same stages as siro_nav for Flutter: advance (up to
/// 500/900 m), prepare (180/350 m) and now (30 m or 3.5 s). A maneuver that follows within
/// 100 m and 7 s is said in the same sentence ("ثم ...") and stays silent on its own.
///
/// Before 2026-12-04 each step was announced as soon as it became current, wherever the
/// vehicle was, and again at every 1 km/500/200/50 m threshold.
public final class InstructionScheduler: @unchecked Sendable {
    private enum Stage { case none, advance, prepare, immediate }

    public static let chainMaxGapMeters = 100.0
    public static let chainMaxGapSeconds = 7.0

    private var lastStepIndex = -1
    private var stage: Stage = .none
    private var chained = Set<Int>()

    public init() {}

    public func reset() {
        lastStepIndex = -1
        stage = .none
        chained.removeAll()
    }

    /// True when `stepIndex` was already said as the tail of a chained announcement.
    public func isChained(_ stepIndex: Int) -> Bool { chained.contains(stepIndex) }

    private static func isSpoken(_ sign: Int) -> Bool { sign != 0 && sign != 5 }

    /// Gap in metres when `step` and `next` are said as one sentence, else nil.
    public static func chainGap(_ step: NavStep, _ next: NavStep?, speedKmh: Double) -> Double? {
        guard let next = next, isSpoken(step.maneuverType), isSpoken(next.maneuverType),
              next.maneuverType != 4 else { return nil }
        let gap = NavPoint(latitude: step.lat, longitude: step.lng)
            .distance(to: NavPoint(latitude: next.lat, longitude: next.lng))
        let mps = max(5.0, speedKmh / 3.6)
        return gap <= chainMaxGapMeters && gap / mps <= chainMaxGapSeconds ? gap : nil
    }

    public func evaluate(currentStep: NavStep, distanceToStepMeters: Double, speedKmh: Double,
                         nextStep: NavStep? = nil) -> NavInstructionEvent? {
        if lastStepIndex != currentStep.index {
            lastStepIndex = currentStep.index
            stage = .none
        }
        if isChained(currentStep.index) { return nil }

        let gap = InstructionScheduler.chainGap(currentStep, nextStep, speedKmh: speedKmh)
        let mps = max(5.0, speedKmh / 3.6)
        let seconds = distanceToStepMeters / mps

        func build(_ priority: Int) -> NavInstructionEvent {
            if gap != nil, let n = nextStep { chained.insert(n.index) }
            return .forStep(currentStep, distanceMeters: distanceToStepMeters, timeSeconds: Int(seconds),
                            priority: priority, follow: gap != nil ? nextStep : nil, gap: gap)
        }

        if distanceToStepMeters <= 30.0 || (distanceToStepMeters < 50.0 && seconds <= 3.5) {
            if stage != .immediate {
                stage = .immediate
                return build(0)
            }
            return nil
        }
        let prepare = speedKmh > 70.0 ? 350.0 : 180.0
        if distanceToStepMeters <= prepare && seconds <= 14.0 {
            if stage == .none || stage == .advance {
                stage = .prepare
                return build(2)
            }
            return nil
        }
        let advance = speedKmh > 80.0 ? 900.0 : 500.0
        if distanceToStepMeters <= advance && seconds <= 35.0 && stage == .none {
            stage = .advance
            return build(2)
        }
        return nil
    }
}

/// Announces each camera once, within its alert distance. Overspeed is checked only when the
/// camera's limit is known (above 0). Before 2026-12-04 overspeed fired on every fix within
/// 300 m and a camera with no limit flagged any speed above 5 km/h.
public final class CameraTracker: @unchecked Sendable {
    private var alertedCameraIds = Set<String>()

    public init() {}

    public func reset() {
        alertedCameraIds.removeAll()
    }

    public func checkCameras(
        currentPosition: NavPoint,
        cameras: [SpeedCamera],
        overspeedToleranceKmh: Double = 5.0
    ) -> [NavEvent] {
        var events: [NavEvent] = []
        for cam in cameras where !alertedCameraIds.contains(cam.id) {
            let dist = currentPosition.distance(to: NavPoint(latitude: cam.lat, longitude: cam.lng))
            guard dist <= cam.alertDistanceMeters else { continue }
            alertedCameraIds.insert(cam.id)
            events.append(.cameraWarning(cam, dist))
            if cam.speedLimitKmh > 0 && currentPosition.speedKmh > cam.speedLimitKmh + overspeedToleranceKmh {
                events.append(.speedLimitExceeded(currentPosition.speedKmh, cam.speedLimitKmh))
            }
        }
        return events
    }
}
