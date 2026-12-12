import Foundation
import CoreLocation
import Observation

/// 用 GPS 記錄跑步軌跡（可在背景持續記錄）。暫停時會切成新的一段，軌跡上就不會出現移動段。
@Observable
final class RunTracker: NSObject, CLLocationManagerDelegate {
    enum State { case idle, running, paused, finished }

    private(set) var state: State = .idle
    private(set) var segments: [[CLLocation]] = []
    private(set) var distance: Double = 0
    private(set) var lastLocation: CLLocation?
    private(set) var authorizationDenied = false
    private var activeStart: Date?
    private var accumulated: TimeInterval = 0

    @ObservationIgnored private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .fitness
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        manager.pausesLocationUpdatesAutomatically = false
    }

    func elapsed(at now: Date = .now) -> TimeInterval {
        accumulated + (activeStart.map { now.timeIntervalSince($0) } ?? 0)
    }

    func prepare() {
        manager.requestWhenInUseAuthorization()
        manager.startUpdatingLocation()   // 先顯示位置，尚未記錄
    }

    func start() {
        segments = [[]]
        distance = 0
        accumulated = 0
        activeStart = .now
        enableBackground()
        manager.startUpdatingLocation()
        state = .running
    }

    func pause() {
        guard state == .running else { return }
        accumulated = elapsed()
        activeStart = nil
        state = .paused
    }

    func resume() {
        guard state == .paused else { return }
        segments.append([])
        activeStart = .now
        state = .running
    }

    func finish() {
        accumulated = elapsed()
        activeStart = nil
        state = .finished
        manager.allowsBackgroundLocationUpdates = false
        manager.stopUpdatingLocation()
    }

    private func enableBackground() {
        // 需要 Info.plist 的 UIBackgroundModes = location
        if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse {
            manager.allowsBackgroundLocationUpdates = true
            manager.showsBackgroundLocationIndicator = true
        }
    }

    // MARK: CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationDenied = manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        for loc in locations where loc.horizontalAccuracy >= 0 && loc.horizontalAccuracy <= 30 {
            lastLocation = loc
            guard state == .running else { continue }
            if let prev = segments[segments.count - 1].last {
                distance += loc.distance(from: prev)
            }
            segments[segments.count - 1].append(loc)
        }
    }
}

/// 跟著規劃路線走：目前在哪一段、這段還剩多遠、有沒有偏離路線。
struct RouteFollower {
    struct Status {
        var legIndex: Int
        var remainingInLeg: Double
        var offRoute: Double
    }

    private struct Point {
        let coord: CLLocationCoordinate2D
        let leg: Int
        let distFromLegStart: Double
    }

    let legs: [PlannedRoute.Leg]
    private var points: [Point] = []
    private var legLengths: [Double] = []
    private(set) var progressIndex = 0

    init(route: PlannedRoute) {
        legs = route.legs
        for (i, leg) in legs.enumerated() {
            var d = 0.0
            var prev: CLLocation?
            for c in leg.coordinates {
                let l = CLLocation(latitude: c.latitude, longitude: c.longitude)
                if let p = prev { d += l.distance(from: p) }
                points.append(Point(coord: c, leg: i, distFromLegStart: d))
                prev = l
            }
            legLengths.append(d)
        }
    }

    /// 只往前找（避免在重疊路段時跳回前面的字）。
    mutating func update(with location: CLLocation) -> Status? {
        guard !points.isEmpty else { return nil }
        let window = min(points.count, progressIndex + 150)
        var best = progressIndex
        var bestD = Double.infinity
        for i in progressIndex..<window {
            let c = points[i].coord
            let d = location.distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < bestD - 0.5 { bestD = d; best = i }
        }
        if bestD < 40 { progressIndex = best }
        let p = points[progressIndex]
        return Status(legIndex: p.leg, remainingInLeg: legLengths[p.leg] - p.distFromLegStart, offRoute: bestD)
    }
}
