import Foundation
import CoreLocation

/// Geographic point for navigation and telemetry.
public struct NavPoint: Codable, Equatable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let heading: Double
    public let speedKmh: Double
    public let altitude: Double
    public let accuracy: Double
    public let timestamp: Date

    public init(
        latitude: Double,
        longitude: Double,
        heading: Double = 0.0,
        speedKmh: Double = 0.0,
        altitude: Double = 0.0,
        accuracy: Double = 5.0,
        timestamp: Date = Date()
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.heading = heading
        self.speedKmh = speedKmh
        self.altitude = altitude
        self.accuracy = accuracy
        self.timestamp = timestamp
    }

    public static func fromCoordinate(_ coordinate: CLLocationCoordinate2D, time: Date = Date()) -> NavPoint {
        return NavPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, timestamp: time)
    }

    /// Haversine formula calculation in meters.
    public func distance(to other: NavPoint) -> Double {
        let earthRadiusMeters = 6371000.0
        let dLat = (other.latitude - latitude) * (.pi / 180.0)
        let dLng = (other.longitude - longitude) * (.pi / 180.0)

        let lat1 = latitude * (.pi / 180.0)
        let lat2 = other.latitude * (.pi / 180.0)

        let a = sin(dLat / 2) * sin(dLat / 2) +
                cos(lat1) * cos(lat2) * sin(dLng / 2) * sin(dLng / 2)
        let c = 2 * atan2(sqrt(a), sqrt(1 - a))
        return earthRadiusMeters * c
    }

    /// Forward bearing in degrees (0..360).
    public func bearing(to other: NavPoint) -> Double {
        let lat1 = latitude * (.pi / 180.0)
        let lat2 = other.latitude * (.pi / 180.0)
        let dLng = (other.longitude - longitude) * (.pi / 180.0)

        let y = sin(dLng) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(dLng)
        let initialBearing = atan2(y, x) * (180.0 / .pi)
        return (initialBearing + 360.0).truncatingRemainder(dividingBy: 360.0)
    }
}

/// Kind of vehicle: sets the routing profile and the GPS distances (same values as siro_nav for Flutter).
public enum NavVehicle: String, Sendable {
    case car, motorcycle, bicycle, walking

    public var routingProfile: String {
        switch self {
        case .car, .motorcycle: return "car"
        case .bicycle: return "bike"
        case .walking: return "foot"
        }
    }

    /// Within this distance the vehicle is drawn on the road; farther, at its real GPS position.
    public var snapToRouteMeters: Double {
        switch self { case .car: return 20; case .motorcycle: return 15; case .bicycle: return 12; case .walking: return 10 }
    }

    /// Farther than this from the route, for the debounce time, requests a new route.
    public var offRouteThresholdMeters: Double {
        switch self { case .car: return 55; case .motorcycle: return 50; case .bicycle: return 40; case .walking: return 35 }
    }
}

public enum NavVoiceGender: String, Sendable {
    case male = "ar"
    case female = "ar_female"
}

/// Navigation configuration for API access and thresholds.
public struct NavConfig: Equatable, Sendable {
    public let apiKey: String
    /// Siro Maps API base, ending in /api.
    public let baseUrl: String
    public let vehicle: NavVehicle
    public let offRouteThresholdMeters: Double
    public let snapToRouteMeters: Double
    public let offRouteDebounceSeconds: Int
    public let overspeedToleranceKmh: Double
    public let arrivalRadiusMeters: Double
    public let language: String
    public let voiceGender: NavVoiceGender
    public let telemetryBatchSize: Int

    public init(
        apiKey: String,
        baseUrl: String = "https://map-saas.intaleqapp.com/api",
        vehicle: NavVehicle = .car,
        offRouteThresholdMeters: Double? = nil,
        snapToRouteMeters: Double? = nil,
        offRouteDebounceSeconds: Int = 2,
        overspeedToleranceKmh: Double = 5.0,
        arrivalRadiusMeters: Double = 20.0,
        language: String = "ar",
        voiceGender: NavVoiceGender = .female,
        telemetryBatchSize: Int = 10
    ) {
        self.apiKey = apiKey
        self.baseUrl = baseUrl
        self.vehicle = vehicle
        self.offRouteThresholdMeters = offRouteThresholdMeters ?? vehicle.offRouteThresholdMeters
        self.snapToRouteMeters = snapToRouteMeters ?? vehicle.snapToRouteMeters
        self.offRouteDebounceSeconds = offRouteDebounceSeconds
        self.overspeedToleranceKmh = overspeedToleranceKmh
        self.arrivalRadiusMeters = arrivalRadiusMeters
        self.language = language
        self.voiceGender = voiceGender
        self.telemetryBatchSize = telemetryBatchSize
    }
}

/// One lane before a maneuver, left to right. `valid` lanes lead to the maneuver.
public struct NavLane: Codable, Equatable, Sendable {
    public let indications: [String]
    public let valid: Bool

    public init(indications: [String], valid: Bool) {
        self.indications = indications
        self.valid = valid
    }
}

/// Turn-by-turn maneuver step.
public struct NavStep: Codable, Equatable, Sendable {
    public let index: Int
    public let instruction: String
    public let streetName: String
    public let maneuverType: Int
    public let exitNumber: Int?
    public let distanceMeters: Double
    public let durationSeconds: Double
    public let lat: Double
    public let lng: Double
    public let coordinateInterval: [Int]
    /// `tunnel` or `bridge` when this maneuver leads into one.
    public let envNext: String?
    /// `kobri` where a bridge is called "كوبري" (Egypt, Saudi Arabia).
    public let envVariant: String?
    public let lanes: [NavLane]?
    public let laneHint: String?

    public init(
        index: Int,
        instruction: String,
        streetName: String = "",
        maneuverType: Int = 0,
        exitNumber: Int? = nil,
        distanceMeters: Double = 0.0,
        durationSeconds: Double = 0.0,
        lat: Double = 0.0,
        lng: Double = 0.0,
        coordinateInterval: [Int] = [0, 0],
        envNext: String? = nil,
        envVariant: String? = nil,
        lanes: [NavLane]? = nil,
        laneHint: String? = nil
    ) {
        self.index = index
        self.instruction = instruction
        self.streetName = streetName
        self.maneuverType = maneuverType
        self.exitNumber = exitNumber
        self.distanceMeters = distanceMeters
        self.durationSeconds = durationSeconds
        self.lat = lat
        self.lng = lng
        self.coordinateInterval = coordinateInterval
        self.envNext = envNext
        self.envVariant = envVariant
        self.lanes = lanes
        self.laneHint = laneHint
    }
}

/// Speed camera on the route. `speedLimitKmh` 0 means unknown: announced, never flagged as overspeed.
public struct SpeedCamera: Codable, Equatable, Sendable {
    public let id: String
    public let speedLimitKmh: Double
    public let lat: Double
    public let lng: Double
    public let alertDistanceMeters: Double

    public init(id: String, speedLimitKmh: Double, lat: Double, lng: Double, alertDistanceMeters: Double = 300) {
        self.id = id
        self.speedLimitKmh = speedLimitKmh
        self.lat = lat
        self.lng = lng
        self.alertDistanceMeters = alertDistanceMeters
    }
}

/// Route model representing parsed geometry and maneuvers.
public struct NavRoute: Equatable, Sendable {
    public let id: String
    public let routeName: String
    public let polyline: [NavPoint]
    public let steps: [NavStep]
    public let speedCameras: [SpeedCamera]
    public let totalDistanceMeters: Double
    public let totalDurationSeconds: Double

    public init(
        id: String,
        routeName: String = "",
        polyline: [NavPoint],
        steps: [NavStep] = [],
        speedCameras: [SpeedCamera] = [],
        totalDistanceMeters: Double,
        totalDurationSeconds: Double
    ) {
        self.id = id
        self.routeName = routeName
        self.polyline = polyline
        self.steps = steps
        self.speedCameras = speedCameras
        self.totalDistanceMeters = totalDistanceMeters
        self.totalDurationSeconds = totalDurationSeconds
    }

    public var isEmpty: Bool { polyline.isEmpty }
    public var isNotEmpty: Bool { !polyline.isEmpty }
}
