import XCTest
@testable import SiroNav

/// Fixes of 2026-12-04: Siro-only routing, maneuver positions, timing, reroute through stops, voice.
final class SiroRoutingRerouteTests: XCTestCase {

    // Real /api/maps/route answer: Amman, Zahran St. to the 5th circle area (16 steps).
    private func body() throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "route_amman", withExtension: "json", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    func testManeuverSitsAtTheStartOfItsInterval() throws {
        let route = try RoutingClient.parseRoute(body())
        XCTAssertEqual(route.steps.count, 16)
        for step in route.steps {
            let p = route.polyline[step.coordinateInterval[0]]
            XCTAssertEqual(step.lat, p.latitude, accuracy: 1e-9)
            XCTAssertEqual(step.lng, p.longitude, accuracy: 1e-9)
        }
        let roundabout = route.steps[5]
        XCTAssertEqual(roundabout.maneuverType, 6)
        XCTAssertEqual(roundabout.exitNumber, 3)
        XCTAssertEqual(roundabout.coordinateInterval[0], 19)
        XCTAssertGreaterThan(route.totalDurationSeconds, 0)
    }

    func testURLGoesToSiroWithProfileStopsAndHeading() throws {
        let cfg = NavConfig(apiKey: "k", vehicle: .bicycle)
        let url = try XCTUnwrap(RoutingClient.buildURL(
            config: cfg, origin: NavPoint(latitude: 31.95, longitude: 35.91),
            destination: NavPoint(latitude: 31.96, longitude: 35.89),
            waypoints: [NavPoint(latitude: 31.955, longitude: 35.90)], headingDegrees: 370, speedKmh: 32.4)).absoluteString
        XCTAssertTrue(url.hasPrefix("https://map-saas.intaleqapp.com/api/maps/route?"))
        XCTAssertTrue(url.contains("profile=bike"))
        XCTAssertTrue(url.contains("stop1Lat=31.955&stop1Lng=35.9"))
        XCTAssertTrue(url.contains("heading=10"))
        XCTAssertTrue(url.contains("speed=32"))
        XCTAssertFalse(url.contains("osrm"))
        XCTAssertEqual(NavConfig(apiKey: "k").offRouteThresholdMeters, 55)
    }

    func testBadBodyIsAnError() {
        XCTAssertThrowsError(try RoutingClient.parseRoute(Data("<html>502</html>".utf8))) {
            XCTAssertEqual(($0 as? NavRouteError)?.code, "ERR_BAD_RESPONSE")
        }
    }

    private final class Recorder: NavigationEngineDelegate {
        var events: [NavEvent] = []
        func navigationEngine(_ engine: NavigationEngine, didReceiveEvent event: NavEvent) { events.append(event) }
    }

    /// Drives the real route at 40 km/h: steps advance in order, each turn is said "now" once, then arrival.
    func testDrivingTheRouteAnnouncesEachTurnOnTime() throws {
        let route = try RoutingClient.parseRoute(body())
        let engine = NavigationEngine(config: NavConfig(apiKey: "k"))
        let rec = Recorder()
        engine.delegate = rec
        XCTAssertTrue(engine.startNavigation(route: route))
        let fixes = NavRouteSimulator(route: route, speedKmh: 40).generateSimulatedFixes(stepIntervalSeconds: 1)

        // First 150 m: next step is the right turn at 223 m (the old parser was several steps ahead).
        var fed = 0
        for f in fixes {
            engine.updateLocation(f); fed += 1
            let last = rec.events.compactMap { if case .progress(let p) = $0 { return p } else { return nil } }.last
            if let p = last, route.totalDistanceMeters - p.remainingDistanceMeters >= 150 { break }
        }
        XCTAssertEqual(engine.currentStepIndex, 2)
        XCTAssertEqual(route.steps[engine.currentStepIndex].maneuverType, 2)

        fixes.dropFirst(fed).forEach { engine.updateLocation($0) }
        XCTAssertTrue(rec.events.contains { if case .arrival = $0 { return true }; return false })
        XCTAssertFalse(rec.events.contains { if case .offRoute = $0 { return true }; return false })

        let now = rec.events.compactMap { e -> NavInstructionEvent? in
            if case .instruction(let i) = e, i.priority == 0 { return i }; return nil
        }
        XCTAssertEqual(now.count, Set(now.map { $0.stepIndex }).count)
        XCTAssertGreaterThanOrEqual(now.count, 5)
        for i in now { XCTAssertLessThanOrEqual(i.distanceMeters, 50) }
        let steps = rec.events.compactMap { if case .progress(let p) = $0 { return p.currentStepIndex } else { return nil } }
        XCTAssertEqual(steps, steps.sorted())
    }

    func testCameraWithoutLimitNeverFlagsOverspeed() {
        let t = CameraTracker()
        let cam = SpeedCamera(id: "c", speedLimitKmh: 0, lat: 31.955, lng: 35.91)
        let ev = t.checkCameras(currentPosition: NavPoint(latitude: 31.9545, longitude: 35.91, speedKmh: 120), cameras: [cam])
        XCTAssertEqual(ev.count, 1)
        XCTAssertTrue(t.checkCameras(currentPosition: NavPoint(latitude: 31.9548, longitude: 35.91, speedKmh: 120), cameras: [cam]).isEmpty)
    }

    func testCloseManeuversAreChainedAndVoiced() {
        let a = NavStep(index: 0, instruction: "يمين", maneuverType: 2, lat: 31.95, lng: 35.91)
        let b = NavStep(index: 1, instruction: "يسار", maneuverType: -2, lat: 31.9505, lng: 35.91)
        let s = InstructionScheduler()
        let first = s.evaluate(currentStep: a, distanceToStepMeters: 25, speedKmh: 30, nextStep: b)!
        XCTAssertEqual(first.followUpManeuverType, -2)
        XCTAssertNil(s.evaluate(currentStep: b, distanceToStepMeters: 25, speedKmh: 30))

        let voice = NavVoiceEngine(gender: .female)
        XCTAssertEqual(voice.catalog.count, 247)
        XCTAssertEqual(voice.clips(for: first), ["turn_right_now", "then_turn_left"])
        XCTAssertNotNil(voice.catalog.url(for: "then_turn_left"))
        XCTAssertNotNil(NavVoiceCatalog(gender: .male).url(for: "rerouting"))
        // Every event the controller speaks has a clip in both packs.
        for id in ["camera_ahead", "speed_warning", "rerouting", "route_updated", "arrived_successfully", "enter_tunnel_now"] {
            XCTAssertNotNil(voice.catalog.url(for: id), id)
        }
    }

    private final class FakeRouting: RoutingClient, @unchecked Sendable {
        var calls: [(origin: NavPoint, stops: [NavPoint], heading: Double?)] = []
        var route: NavRoute?
        var fail = false
        override func getRoute(origin: NavPoint, destination: NavPoint, locale: String? = nil, waypoints: [NavPoint] = [],
                               headingDegrees: Double? = nil, speedKmh: Double? = nil) async throws -> NavRoute {
            calls.append((origin, waypoints, headingDegrees))
            if fail { throw NavRouteError("ERR_NETWORK", "x") }
            return route!
        }
    }

    private final class Listener: SiroNavListener {
        var rerouted: NavRoute?
        var failures = 0
        func onInstructionChanged(_ instruction: NavInstructionEvent) {}
        func onProgressUpdated(_ progress: NavProgressEvent) {}
        func onSpeedExceeded(currentSpeed: Double, speedLimit: Double) {}
        func onCameraApproaching(camera: SpeedCamera, distance: Double) {}
        func onTripArrived(totals: NavTripTotals) {}
        func onError(_ error: String) {}
        func onRerouted(_ route: NavRoute) { rerouted = route }
        func onRerouteFailed(code: String, message: String) { failures += 1 }
    }

    /// Leaving the route fetches a new one from the driver's spot, through the stop not reached yet.
    @MainActor
    func testOffRouteReroutesThroughPendingStops() async throws {
        let route = try RoutingClient.parseRoute(body())
        let fake = FakeRouting(config: NavConfig(apiKey: "k"))
        fake.route = route
        let nav = SiroNavController(config: NavConfig(apiKey: "k"), routingClient: fake)
        nav.voiceEngine.isMuted = true
        let listener = Listener()
        nav.listener = listener
        let stop = route.polyline[route.polyline.count / 2]
        XCTAssertTrue(nav.startNavigation(route: route, destination: route.polyline.last, waypoints: [stop]))

        let t0 = Date()
        nav.updateLocation(NavPoint(latitude: route.polyline[0].latitude, longitude: route.polyline[0].longitude,
                                    speedKmh: 30, timestamp: t0))
        // 300 m east of the start for 4 s, heading unknown (-1): derived from movement (north).
        for i in 0...4 {
            nav.updateLocation(NavPoint(latitude: 31.9539 + Double(i) * 0.0001, longitude: 35.9140, heading: -1,
                                        speedKmh: 30, timestamp: t0.addingTimeInterval(1 + Double(i))))
        }
        for _ in 0..<50 where listener.rerouted == nil { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(fake.calls.count, 1)
        XCTAssertEqual(fake.calls.first?.stops, [stop])
        XCTAssertEqual(fake.calls.first?.heading ?? -1, 0, accuracy: 1)
        XCTAssertNotNil(listener.rerouted)
        XCTAssertEqual(nav.engine.status, .navigating)
        XCTAssertFalse(nav.isRerouting)
    }

    @MainActor
    func testFailedRerouteTriesAgain() async throws {
        let route = try RoutingClient.parseRoute(body())
        let fake = FakeRouting(config: NavConfig(apiKey: "k"))
        fake.fail = true
        let nav = SiroNavController(config: NavConfig(apiKey: "k"), routingClient: fake)
        nav.voiceEngine.isMuted = true
        let listener = Listener()
        nav.listener = listener
        nav.startNavigation(route: route)
        let t0 = Date()
        for i in 0...8 {
            nav.updateLocation(NavPoint(latitude: 31.9539, longitude: 35.9140, speedKmh: 0, timestamp: t0.addingTimeInterval(Double(i))))
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertGreaterThanOrEqual(fake.calls.count, 2)
        XCTAssertGreaterThanOrEqual(listener.failures, 1)
        XCTAssertEqual(nav.engine.status, .navigating)
    }

    /// Against the live API; skipped unless SIRO_LIVE_KEY is set.
    func testLiveRouteWithStopAndWrongKey() async throws {
        let key = ProcessInfo.processInfo.environment["SIRO_LIVE_KEY"] ?? ""
        try XCTSkipIf(key.isEmpty, "SIRO_LIVE_KEY not set")
        let a = NavPoint(latitude: 31.9539, longitude: 35.9106), b = NavPoint(latitude: 31.9870, longitude: 35.8710)
        let stop = NavPoint(latitude: 31.9700, longitude: 35.8950)
        let route = try await RoutingClient(config: NavConfig(apiKey: key)).getRoute(origin: a, destination: b, waypoints: [stop])
        XCTAssertGreaterThan(route.steps.count, 3)
        XCTAssertLessThan(route.polyline.map { $0.distance(to: stop) }.min()!, 60)
        let bike = try await RoutingClient(config: NavConfig(apiKey: key, vehicle: .bicycle))
            .getRoute(origin: a, destination: b, headingDegrees: 90, speedKmh: 20)
        let car = try await RoutingClient(config: NavConfig(apiKey: key)).getRoute(origin: a, destination: b)
        XCTAssertGreaterThan(bike.totalDurationSeconds, car.totalDurationSeconds * 1.5)

        let engine = NavigationEngine(config: NavConfig(apiKey: key))
        let rec = Recorder()
        engine.delegate = rec
        engine.startNavigation(route: route)
        NavRouteSimulator(route: route, speedKmh: 50).generateSimulatedFixes(stepIntervalSeconds: 1).forEach { engine.updateLocation($0) }
        XCTAssertTrue(rec.events.contains { if case .arrival = $0 { return true }; return false })
        print("live: \(Int(route.totalDistanceMeters)) m, \(route.steps.count) steps")

        do {
            _ = try await RoutingClient(config: NavConfig(apiKey: "siro_live_eval_ios_key")).getRoute(origin: a, destination: b)
            XCTFail("a fake key must not produce a route")
        } catch let e as NavRouteError {
            XCTAssertEqual(e.code, "ERR_UNAUTHORIZED_API_KEY")
        }
    }
}
