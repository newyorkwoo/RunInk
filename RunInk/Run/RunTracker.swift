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
        // 先顯示位置，尚未記錄；走去起點的路上螢幕關著也要能語音導航
        enableBackground()
        manager.startUpdatingLocation()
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
        if state != .finished { enableBackground() }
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
        /// 這段已經跑了多遠（公尺）
        var distanceInLeg: Double
        var remainingInLeg: Double
        var offRoute: Double
    }

    private struct Point {
        let location: CLLocation
        let leg: Int
        let distFromLegStart: Double
        /// 從整條路線起點算起的距離
        let distFromStart: Double
    }

    /// 路線每隔多少公尺取一點。道路資料在長直路上可能好幾百公尺才一個點，不補點的話會誤判偏離路線。
    static let spacing = 10.0
    /// 往前最多找多遠
    static let lookAhead = 1_500.0
    /// 每往前 1 公尺，要再「近」多少公尺才會被選上。
    /// 避免 GPS 飄移時跳到後面剛好經過附近的段落（例如平行的另一筆、交叉的筆畫）。
    static let aheadPenalty = 0.15
    /// 離路線多近才算「在路線上」並更新進度
    static let onRouteDistance = 40.0

    let legs: [PlannedRoute.Leg]
    private var points: [Point] = []
    private var legLengths: [Double] = []
    private(set) var progressIndex = 0

    init(route: PlannedRoute) {
        legs = route.legs
        var total = 0.0
        for (i, leg) in legs.enumerated() {
            var d = 0.0
            var prev: CLLocationCoordinate2D?
            for c in leg.coordinates {
                if let p = prev {
                    let segment = CLLocation(latitude: p.latitude, longitude: p.longitude)
                        .distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
                    let k = max(1, Int((segment / Self.spacing).rounded(.up)))
                    for j in 1...k {
                        let t = Double(j) / Double(k)
                        let q = CLLocation(latitude: p.latitude + (c.latitude - p.latitude) * t,
                                           longitude: p.longitude + (c.longitude - p.longitude) * t)
                        points.append(Point(location: q, leg: i,
                                            distFromLegStart: d + segment * t,
                                            distFromStart: total + d + segment * t))
                    }
                    d += segment
                } else {
                    points.append(Point(location: CLLocation(latitude: c.latitude, longitude: c.longitude),
                                        leg: i, distFromLegStart: 0, distFromStart: total))
                }
                prev = c
            }
            legLengths.append(d)
            total += d
        }
    }

    /// 只往前找，而且越往後的點要近很多才會被選上。
    mutating func update(with location: CLLocation) -> Status? {
        guard !points.isEmpty else { return nil }
        let base = points[progressIndex].distFromStart
        var best = progressIndex
        var bestScore = Double.infinity
        var bestD = Double.infinity
        var nearest = Double.infinity
        var i = progressIndex
        // 至少看下一個點，避免某段特別長時卡住
        while i < points.count && (i <= progressIndex + 1 || points[i].distFromStart - base <= Self.lookAhead) {
            let d = location.distance(from: points[i].location)
            let score = d + Self.aheadPenalty * (points[i].distFromStart - base)
            if score < bestScore { bestScore = score; best = i; bestD = d }
            nearest = min(nearest, d)
            i += 1
        }
        if bestD < Self.onRouteDistance { progressIndex = best }
        let p = points[progressIndex]
        return Status(legIndex: p.leg, distanceInLeg: p.distFromLegStart,
                      remainingInLeg: legLengths[p.leg] - p.distFromLegStart, offRoute: nearest)
    }
}
