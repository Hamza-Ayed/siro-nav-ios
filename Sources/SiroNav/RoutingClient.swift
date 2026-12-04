import Foundation

/// Why a route could not be fetched. `code` is stable to branch on; `message` is Arabic and
/// safe to show to the driver.
public struct NavRouteError: Error, Equatable, LocalizedError, Sendable {
    public let code: String
    public let message: String
    public let statusCode: Int?

    public init(_ code: String, _ message: String, statusCode: Int? = nil) {
        self.code = code
        self.message = message
        self.statusCode = statusCode
    }

    public var errorDescription: String? { message }
}

/// Fetches routes from Siro Maps only (`GET {baseUrl}/maps/route`).
///
/// Before 2026-12-04 this client called only the public OSRM demo server
/// (router.project-osrm.org): trips ran on another provider's roads, without the customer's key,
/// on a server that forbids production use.
open class RoutingClient: @unchecked Sendable {
    public let config: NavConfig
    private let session: URLSession

    public init(config: NavConfig, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    /// Route from `origin` to `destination` through `waypoints` in order (the server allows 3).
    /// `headingDegrees` and `speedKmh` tell the server which way the vehicle is moving, so a
    /// reroute does not start behind it or with a U-turn.
    open func getRoute(
        origin: NavPoint,
        destination: NavPoint,
        locale: String? = nil,
        waypoints: [NavPoint] = [],
        headingDegrees: Double? = nil,
        speedKmh: Double? = nil
    ) async throws -> NavRoute {
        guard let url = RoutingClient.buildURL(config: config, origin: origin, destination: destination,
                                               locale: locale, waypoints: waypoints,
                                               headingDegrees: headingDegrees, speedKmh: speedKmh) else {
            throw NavRouteError("ERR_BAD_REQUEST", "طلب مسار غير صالح.")
        }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(config.apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("SiroNav-iOS/0.2.0", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let e as URLError where e.code == .timedOut {
            throw NavRouteError("ERR_ROUTE_TIMEOUT", "انتهت مهلة حساب المسار، تحقق من الاتصال وحاول مرة أخرى.")
        } catch {
            throw NavRouteError("ERR_NETWORK", "تعذر الوصول إلى خادم سيرو للمسارات.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200: return try RoutingClient.parseRoute(data)
        case 401, 403:
            throw NavRouteError("ERR_UNAUTHORIZED_API_KEY", "مفتاح API غير صالح أو منتهي الاشتراك.", statusCode: status)
        case 422:
            throw NavRouteError("ERR_OUT_OF_COVERAGE",
                                RoutingClient.serverMessage(data) ?? "الموقع المحدد خارج نطاق شبكة الطرق المعتمدة.",
                                statusCode: status)
        default:
            throw NavRouteError("ERR_ROUTE_FAILED",
                                RoutingClient.serverMessage(data) ?? "تعذر حساب المسار حالياً (\(status)).",
                                statusCode: status)
        }
    }

    public static func buildURL(
        config: NavConfig,
        origin: NavPoint,
        destination: NavPoint,
        locale: String? = nil,
        waypoints: [NavPoint] = [],
        headingDegrees: Double? = nil,
        speedKmh: Double? = nil
    ) -> URL? {
        var items = [
            URLQueryItem(name: "fromLat", value: "\(origin.latitude)"),
            URLQueryItem(name: "fromLng", value: "\(origin.longitude)"),
            URLQueryItem(name: "toLat", value: "\(destination.latitude)"),
            URLQueryItem(name: "toLng", value: "\(destination.longitude)"),
            URLQueryItem(name: "steps", value: "true"),
            URLQueryItem(name: "alternatives", value: "false"),
            URLQueryItem(name: "lang", value: locale ?? config.language),
            URLQueryItem(name: "profile", value: config.vehicle.routingProfile)
        ]
        if let h = headingDegrees, h >= 0 {
            items.append(URLQueryItem(name: "heading", value: "\(Int((h.truncatingRemainder(dividingBy: 360)).rounded()))"))
            if let s = speedKmh, s >= 0 { items.append(URLQueryItem(name: "speed", value: "\(Int(s.rounded()))")) }
        }
        for (i, w) in waypoints.prefix(3).enumerated() {
            items.append(URLQueryItem(name: "stop\(i + 1)Lat", value: "\(w.latitude)"))
            items.append(URLQueryItem(name: "stop\(i + 1)Lng", value: "\(w.longitude)"))
        }
        let base = config.baseUrl.hasSuffix("/") ? String(config.baseUrl.dropLast()) : config.baseUrl
        var comps = URLComponents(string: base + "/maps/route")
        comps?.queryItems = items
        return comps?.url
    }

    /// Converts a `/api/maps/route` body into a `NavRoute`.
    public static func parseRoute(_ data: Data) throws -> NavRoute {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw NavRouteError("ERR_BAD_RESPONSE", "رد غير متوقع من خادم المسارات.")
        }
        let polyline: [NavPoint]
        do {
            polyline = try PolylineCodec.decode(json["points"] as? String ?? "")
        } catch {
            throw NavRouteError("ERR_BAD_RESPONSE", "هندسة المسار غير صالحة.")
        }
        guard polyline.count >= 2 else { throw NavRouteError("ERR_NO_ROUTE", "لا يوجد مسار قابل للسير بين النقطتين.") }

        func num(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue }
        func str(_ v: Any?) -> String? { (v as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let last = polyline.count - 1

        var steps: [NavStep] = []
        for (i, o) in ((json["instructions"] as? [[String: Any]]) ?? []).enumerated() {
            let interval = (o["interval"] as? [NSNumber])?.map { $0.intValue } ?? [0, 0]
            let start = min(max(interval.first ?? 0, 0), last)
            let end = min(max(interval.count > 1 ? interval[1] : start, 0), last)
            // The maneuver happens where this instruction's segment begins.
            let at = polyline[start]
            let lanes = (o["lanes"] as? [[String: Any]])?.map {
                NavLane(indications: ($0["indications"] as? [String]) ?? ["none"], valid: ($0["valid"] as? Bool) ?? false)
            }
            steps.append(NavStep(
                index: i,
                instruction: o["text"] as? String ?? "",
                streetName: o["street_name"] as? String ?? "",
                maneuverType: (o["sign"] as? NSNumber)?.intValue ?? 0,
                exitNumber: (o["exit_number"] as? NSNumber)?.intValue,
                distanceMeters: num(o["distance"]) ?? 0,
                durationSeconds: (num(o["time"]) ?? 0) / 1000.0,
                lat: at.latitude,
                lng: at.longitude,
                coordinateInterval: [start, end],
                envNext: str(o["env_next"]),
                envVariant: str(o["env_variant"]),
                lanes: (lanes?.isEmpty ?? true) ? nil : lanes,
                laneHint: str(o["lane_hint"])
            ))
        }

        var cameras: [SpeedCamera] = []
        for (i, c) in ((json["speedCameras"] as? [[String: Any]]) ?? []).enumerated() {
            guard let lat = num(c["lat"]), let lng = num(c["lng"]) else { continue }
            cameras.append(SpeedCamera(id: "cam_\(lat)_\(lng)_\(i)", speedLimitKmh: num(c["speedLimitKmh"]) ?? 0, lat: lat, lng: lng))
        }

        return NavRoute(
            id: "siro_route_\(Int(Date().timeIntervalSince1970 * 1000))",
            routeName: json["routeName"] as? String ?? "المسار المباشر الأسرع",
            polyline: polyline,
            steps: steps,
            speedCameras: cameras,
            totalDistanceMeters: num(json["distance"]) ?? 0,
            totalDurationSeconds: num(json["duration"]) ?? 0
        )
    }

    private static func serverMessage(_ data: Data) -> String? {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String
    }
}
