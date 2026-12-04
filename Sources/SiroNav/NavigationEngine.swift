import Foundation

public enum NavigationStatus: Sendable {
    case idle
    case authenticating
    case navigating
    case rerouting
    case arrived
    case error
}

public protocol NavigationEngineDelegate: AnyObject {
    func navigationEngine(_ engine: NavigationEngine, didReceiveEvent event: NavEvent)
}

public final class NavigationEngine: @unchecked Sendable {
    public let config: NavConfig
    public weak var delegate: NavigationEngineDelegate?

    private let telemetryCollector: TelemetryCollector
    private let instructionScheduler = InstructionScheduler()
    private let cameraTracker = CameraTracker()

    private(set) public var status: NavigationStatus = .idle
    private(set) public var activeRoute: NavRoute?
    private(set) public var currentStepIndex: Int = 0
    private(set) public var lastKnownSegmentIndex: Int = 0
    private(set) public var displayPoint: NavPoint?

    private var offRouteStartTime: Date?
    private var isRerouting = false

    public init(config: NavConfig) {
        self.config = config
        self.telemetryCollector = TelemetryCollector(config: config)
    }

    public var cumulativeDistanceMeters: Double {
        telemetryCollector.cumulativeDistanceMeters
    }

    public func startNavigation(route: NavRoute) -> Bool {
        status = .authenticating

        // Licensing check
        let trimmedKey = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedKey.isEmpty || trimmedKey.contains(" ") {
            status = .error
            delegate?.navigationEngine(self, didReceiveEvent: .authError("ERR_INVALID_API_KEY", "Siro Maps API key is invalid or empty"))
            return false
        }

        guard route.isNotEmpty else {
            status = .error
            return false
        }

        activeRoute = route
        displayPoint = nil
        currentStepIndex = 0
        lastKnownSegmentIndex = 0
        offRouteStartTime = nil
        isRerouting = false
        instructionScheduler.reset()
        cameraTracker.reset()

        status = .navigating

        announceFirstStep(of: route)

        return true
    }

    public func updateLocation(_ rawPoint: NavPoint) {
        guard status == .navigating, let route = activeRoute else { return }

        telemetryCollector.recordPoint(rawPoint)

        if rawPoint.accuracy > 40.0 {
            delegate?.navigationEngine(self, didReceiveEvent: .gpsSignalDegraded(rawPoint.accuracy))
        }

        let snapped = MapMatcher.snapToPolyline(
            rawPoint: rawPoint,
            polyline: route.polyline,
            lastKnownSegmentIndex: lastKnownSegmentIndex
        )
        lastKnownSegmentIndex = snapped.segmentIndex

        // A poor fix wanders farther; give it room before calling it off-route.
        let threshold = config.offRouteThresholdMeters + (rawPoint.accuracy > 15 ? 10 : 0)
        if snapped.crossTrackDistanceMeters > threshold {
            displayPoint = rawPoint
            handleOffRoute(rawPoint, deviationMeters: snapped.crossTrackDistanceMeters)
            return
        }

        offRouteStartTime = nil
        // On the road only when actually on it; near the route but off the road (a car park)
        // the driver sees the real position.
        displayPoint = snapped.crossTrackDistanceMeters <= config.snapToRouteMeters ? snapped.snappedPoint : rawPoint

        updateStepProgression(snapped.snappedPoint)

        // Arrival detection
        if let dest = route.polyline.last, snapped.snappedPoint.distance(to: dest) <= config.arrivalRadiusMeters {
            status = .arrived
            delegate?.navigationEngine(self, didReceiveEvent: .arrival(snapped.snappedPoint, telemetryCollector.cumulativeDistanceMeters))
            stopNavigation()
            return
        }

        // Progress
        let remainingDist = max(0.0, route.totalDistanceMeters - snapped.distanceAlongRouteMeters)
        let fraction = route.totalDistanceMeters > 0 ? min(1.0, max(0.0, snapped.distanceAlongRouteMeters / route.totalDistanceMeters)) : 1.0

        let currentStep = currentStepIndex < route.steps.count ? route.steps[currentStepIndex] : route.steps.last
        let distToManeuver: Double
        if let step = currentStep {
            distToManeuver = snapped.snappedPoint.distance(to: NavPoint(latitude: step.lat, longitude: step.lng))
        } else {
            distToManeuver = remainingDist
        }

        // The route's own time, scaled to what is left (was a flat 40 km/h before 2026-12-04).
        let remainingSeconds = route.totalDistanceMeters > 0 && route.totalDurationSeconds > 0
            ? route.totalDurationSeconds * remainingDist / route.totalDistanceMeters
            : remainingDist / 11.0

        let progress = NavProgressEvent(
            rawPosition: rawPoint,
            snappedPosition: displayPoint ?? snapped.snappedPoint,
            distanceToNextManeuverMeters: distToManeuver,
            remainingDistanceMeters: remainingDist,
            remainingDurationSeconds: Int(remainingSeconds),
            currentSpeedKmh: rawPoint.speedKmh,
            currentStepIndex: currentStepIndex,
            progressFraction: fraction
        )
        delegate?.navigationEngine(self, didReceiveEvent: .progress(progress))

        if let step = currentStep,
           let instEvent = instructionScheduler.evaluate(
            currentStep: step, distanceToStepMeters: distToManeuver, speedKmh: rawPoint.speedKmh,
            nextStep: currentStepIndex + 1 < route.steps.count ? route.steps[currentStepIndex + 1] : nil) {
            delegate?.navigationEngine(self, didReceiveEvent: .instruction(instEvent))
        }

        let camEvents = cameraTracker.checkCameras(
            currentPosition: rawPoint,
            cameras: route.speedCameras,
            overspeedToleranceKmh: config.overspeedToleranceKmh
        )
        for ev in camEvents {
            delegate?.navigationEngine(self, didReceiveEvent: ev)
        }
    }

    private func handleOffRoute(_ rawPoint: NavPoint, deviationMeters: Double) {
        // GPS time, not the wall clock: a burst of buffered fixes does not count as seconds off-route.
        let now = rawPoint.timestamp
        if offRouteStartTime == nil {
            offRouteStartTime = now
        }

        let elapsed = Int(now.timeIntervalSince(offRouteStartTime!))
        delegate?.navigationEngine(self, didReceiveEvent: .offRoute(NavOffRouteEvent(currentPosition: rawPoint, deviationMeters: deviationMeters, offRouteDurationSeconds: elapsed)))

        if elapsed >= config.offRouteDebounceSeconds && !isRerouting {
            isRerouting = true
            status = .rerouting
            delegate?.navigationEngine(self, didReceiveEvent: .rerouteTriggered(NavRerouteTriggeredEvent(deviationPoint: rawPoint, reason: "continuous_deviation_detected")))
        }
    }

    private func updateStepProgression(_ snappedPoint: NavPoint) {
        guard let route = activeRoute, !route.steps.isEmpty else { return }

        while currentStepIndex < route.steps.count - 1 {
            let step = route.steps[currentStepIndex]
            let target = NavPoint(latitude: step.lat, longitude: step.lng)
            if snappedPoint.distance(to: target) < 25.0 {
                currentStepIndex += 1
                // Already said as the tail of the previous announcement.
                if instructionScheduler.isChained(currentStepIndex) { continue }
                let nextStep = route.steps[currentStepIndex]
                let ev = NavInstructionEvent.forStep(nextStep, distanceMeters: nextStep.distanceMeters,
                                                     timeSeconds: Int(nextStep.durationSeconds), priority: 2)
                delegate?.navigationEngine(self, didReceiveEvent: .instruction(ev))
            } else {
                break
            }
        }
    }

    public func updateRouteAfterReroute(_ newRoute: NavRoute) {
        activeRoute = newRoute
        currentStepIndex = 0
        lastKnownSegmentIndex = 0
        offRouteStartTime = nil
        isRerouting = false
        status = .navigating
        instructionScheduler.reset()
        cameraTracker.reset()
        delegate?.navigationEngine(self, didReceiveEvent: .rerouteSuccess(newRoute))
        announceFirstStep(of: newRoute)
    }

    /// Lets the engine ask for a new route again after a failed attempt.
    public func rerouteFailed() {
        if status == .rerouting { status = .navigating }
        isRerouting = false
        offRouteStartTime = nil
    }

    private func announceFirstStep(of route: NavRoute) {
        guard let first = route.steps.first else { return }
        delegate?.navigationEngine(self, didReceiveEvent: .instruction(
            .forStep(first, distanceMeters: first.distanceMeters, timeSeconds: Int(first.durationSeconds), priority: 2)))
    }

    public func stopNavigation() {
        if status != .arrived { status = .idle }
        displayPoint = nil
        isRerouting = false
        telemetryCollector.flush()
    }
}
