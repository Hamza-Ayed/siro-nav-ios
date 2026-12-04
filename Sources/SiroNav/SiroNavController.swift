import Foundation
import CoreLocation

public enum NavTripPhase: Sendable {
    case pickup
    case trip
}

public protocol SiroNavListener: AnyObject {
    func onInstructionChanged(_ instruction: NavInstructionEvent)
    func onProgressUpdated(_ progress: NavProgressEvent)
    func onSpeedExceeded(currentSpeed: Double, speedLimit: Double)
    func onCameraApproaching(camera: SpeedCamera, distance: Double)
    func onTripArrived(totals: NavTripTotals)
    func onError(_ error: String)

    /// Every fix: where to draw the vehicle (on the road, or the raw fix when off it).
    func onVehicleMoved(_ position: NavPoint)
    /// The driver left the route and a new one is being fetched.
    func onRerouting(from: NavPoint)
    /// A new route replaced the old one; redraw it.
    func onRerouted(_ route: NavRoute)
    func onRerouteFailed(code: String, message: String)
    func onWaypointReached(index: Int)
}

public extension SiroNavListener {
    func onVehicleMoved(_ position: NavPoint) {}
    func onRerouting(from: NavPoint) {}
    func onRerouted(_ route: NavRoute) {}
    func onRerouteFailed(code: String, message: String) {}
    func onWaypointReached(index: Int) {}
}

/// One navigation session.
///
/// ```swift
/// let nav = SiroNavController(config: NavConfig(apiKey: key))
/// Task { try await nav.navigate(from: origin, to: destination, waypoints: [stop]) }
/// // then feed GPS: nav.updateLocation(location)
/// ```
///
/// `navigate` fetches the route from Siro Maps. When the driver leaves the route the controller
/// fetches a new one by itself, through the stops not reached yet, from the driver's position and
/// heading (before 2026-12-04 the engine reported the deviation and nothing fetched a route).
///
/// Call it from the main thread; listener calls arrive there.
public final class SiroNavController: NSObject, @unchecked Sendable, NavigationEngineDelegate, CLLocationManagerDelegate {
    public static let waypointReachedMeters = 60.0
    private static let minMoveForHeading = 3.0

    public let config: NavConfig
    public let engine: NavigationEngine
    public let voiceEngine: NavVoiceEngine
    private let routingClient: RoutingClient
    private var tripMeter: NavTripMeter?

    public weak var listener: SiroNavListener?

    private(set) public var isNavigating = false
    private(set) public var isRerouting = false

    public var activeRoute: NavRoute? {
        return engine.activeRoute
    }
    private(set) public var lastTripTotals: NavTripTotals?
    private(set) public var currentInstruction: NavInstructionEvent?
    private(set) public var currentProgress: NavProgressEvent?
    private(set) public var activeError: String?
    private(set) public var tripStartTime: Date?
    /// Stops not reached yet, in order. A reroute goes through them.
    private(set) public var pendingWaypoints: [NavPoint] = []

    private var destination: NavPoint?
    private var waypointsReached = 0
    private var motionAnchor: NavPoint?
    private var rerouteTask: Task<Void, Never>?

    public init(config: NavConfig, routingClient: RoutingClient? = nil, voiceEngine: NavVoiceEngine? = nil) {
        self.config = config
        self.engine = NavigationEngine(config: config)
        self.routingClient = routingClient ?? RoutingClient(config: config)
        self.voiceEngine = voiceEngine ?? NavVoiceEngine(gender: config.voiceGender)
        super.init()
        self.engine.delegate = self
    }

    /// Fetches the route through `waypoints` (up to 3) and starts guidance.
    /// Throws `NavRouteError` when no route can be fetched.
    @discardableResult
    public func navigate(from origin: NavPoint, to destination: NavPoint, waypoints: [NavPoint] = [],
                         fare: NavFareConfig? = nil) async throws -> NavRoute {
        do {
            let route = try await routingClient.getRoute(origin: origin, destination: destination, waypoints: waypoints)
            await MainActor.run {
                _ = self.startNavigation(route: route, fare: fare, destination: destination, waypoints: waypoints)
            }
            return route
        } catch let e as NavRouteError {
            await MainActor.run {
                self.activeError = e.message
                self.listener?.onError(e.message)
            }
            throw e
        }
    }

    /// Starts guidance on a route you fetched yourself. Give `destination` (and `waypoints`) so the
    /// controller can reroute; without it the route's last point is used.
    @discardableResult
    public func startNavigation(
        route: NavRoute,
        fare: NavFareConfig? = nil,
        destination: NavPoint? = nil,
        waypoints: [NavPoint] = []
    ) -> Bool {
        tripMeter = fare.map { NavTripMeter(config: $0) }
        tripStartTime = Date()
        self.destination = destination ?? route.polyline.last
        pendingWaypoints = Array(waypoints.prefix(3))
        waypointsReached = 0
        motionAnchor = nil
        let started = engine.startNavigation(route: route)
        if started {
            isNavigating = true
            activeError = nil
        }
        return started
    }

    public func stopNavigation() {
        rerouteTask?.cancel()
        rerouteTask = nil
        isRerouting = false
        engine.stopNavigation()
        isNavigating = false
        pendingWaypoints = []
        voiceEngine.stop()
    }

    public func updateLocation(_ location: CLLocation) {
        updateLocation(NavPoint(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            heading: location.course,   // -1 when unknown: derived from movement below
            speedKmh: location.speed >= 0 ? location.speed * 3.6 : -1,
            altitude: location.altitude,
            accuracy: location.horizontalAccuracy,
            timestamp: location.timestamp
        ))
    }

    /// Feeds one fix. Heading or speed below 0 means unknown; they are derived from movement.
    public func updateLocation(_ raw: NavPoint) {
        guard isNavigating else { return }
        let point = withMotion(raw)
        engine.updateLocation(point)

        if let stop = pendingWaypoints.first, stop.distance(to: point) <= SiroNavController.waypointReachedMeters {
            pendingWaypoints.removeFirst()
            let index = waypointsReached
            waypointsReached += 1
            listener?.onWaypointReached(index: index)
            navigationEngine(engine, didReceiveEvent: .waypointReached(index, point))
        }

        listener?.onVehicleMoved(engine.displayPoint ?? point)
        if let meter = tripMeter {
            lastTripTotals = meter.addFix(point)
        }
    }

    /// iOS gives no course at walking speed and often in slow traffic (-1): fill it from the last
    /// fix that moved 3 m or more, so the arrow and the reroute heading stay right.
    private func withMotion(_ p: NavPoint) -> NavPoint {
        var heading = p.heading
        var speed = p.speedKmh
        var moved = 0.0
        if let a = motionAnchor {
            moved = a.distance(to: p)
            let seconds = p.timestamp.timeIntervalSince(a.timestamp)
            if heading < 0 && moved >= SiroNavController.minMoveForHeading { heading = a.bearing(to: p) }
            if speed < 0 && seconds > 0 && seconds <= 30 { speed = moved / seconds * 3.6 }
        }
        if heading < 0 { heading = motionAnchor?.heading ?? 0 }
        if speed < 0 { speed = 0 }
        let fixed = NavPoint(latitude: p.latitude, longitude: p.longitude, heading: heading, speedKmh: speed,
                             altitude: p.altitude, accuracy: p.accuracy, timestamp: p.timestamp)
        if motionAnchor == nil || moved >= SiroNavController.minMoveForHeading { motionAnchor = fixed }
        return fixed
    }

    private func reroute(from: NavPoint) {
        guard let dest = destination else { engine.rerouteFailed(); return }
        isRerouting = true
        listener?.onRerouting(from: from)
        let moving = from.speedKmh >= 5
        let stops = pendingWaypoints
        rerouteTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                let route = try await self.routingClient.getRoute(
                    origin: from, destination: dest, waypoints: stops,
                    headingDegrees: moving ? from.heading : nil, speedKmh: moving ? from.speedKmh : nil)
                await MainActor.run {
                    self.isRerouting = false
                    if self.isNavigating && !Task.isCancelled { self.engine.updateRouteAfterReroute(route) }
                }
            } catch {
                let e = error as? NavRouteError ?? NavRouteError("ERR_NETWORK", "تعذر تحديث المسار.")
                await MainActor.run {
                    self.isRerouting = false
                    self.engine.rerouteFailed()
                    self.navigationEngine(self.engine, didReceiveEvent: .rerouteFailed(e.code, e.message))
                }
            }
        }
    }

    public func navigationEngine(_ engine: NavigationEngine, didReceiveEvent event: NavEvent) {
        voiceEngine.handle(event)
        switch event {
        case .instruction(let inst):
            currentInstruction = inst
            listener?.onInstructionChanged(inst)
        case .progress(let prog):
            currentProgress = prog
            listener?.onProgressUpdated(prog)
        case .speedLimitExceeded(let current, let limit):
            listener?.onSpeedExceeded(currentSpeed: current, speedLimit: limit)
        case .cameraWarning(let cam, let dist):
            listener?.onCameraApproaching(camera: cam, distance: dist)
        case .rerouteTriggered(let ev):
            reroute(from: ev.deviationPoint)
        case .rerouteSuccess(let route):
            listener?.onRerouted(route)
        case .rerouteFailed(let code, let message):
            listener?.onRerouteFailed(code: code, message: message)
        case .arrival(_, _):
            isNavigating = false
            pendingWaypoints = []
            let totals = tripMeter?.totals ?? NavTripTotals(distanceKm: engine.cumulativeDistanceMeters / 1000.0, waitingMinutes: 0.0, fare: 0.0, currency: "JOD")
            lastTripTotals = totals
            listener?.onTripArrived(totals: totals)
        case .authError(_, let msg):
            activeError = msg
            listener?.onError(msg)
        default:
            break
        }
    }
}
