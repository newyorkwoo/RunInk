import Foundation
import MapKit
import Observation

/// 從目前位置導航到第 1 筆的起點：用 Apple 地圖的步行路線，快到每個轉彎時念出指示。
/// 偏離路線就重新規劃；拿不到路線（例如沒有網路）時，改說「往哪個方向走多遠」。
@MainActor
@Observable
final class ApproachNavigator {
    let target: CLLocationCoordinate2D
    private(set) var route: MKRoute?
    private(set) var distanceToTarget: Double?
    /// 目前要照著做的指示（顯示在畫面上）
    private(set) var currentInstruction: String?
    private(set) var arrived = false

    /// 念出提示
    @ObservationIgnored var speak: (String) -> Void = { _ in }

    /// 離起點多近算到達（公尺）
    static let arrivalRadius = 25.0
    /// 轉彎前多少公尺提示
    static let stepLead = 30.0
    /// 離步行路線多遠就重新規劃
    static let rerouteDistance = 50.0
    static let minRerouteInterval: TimeInterval = 20
    /// 沒有步行路線時，多久提醒一次方向
    static let fallbackInterval: TimeInterval = 60

    @ObservationIgnored private var announcedSteps = Set<Int>()
    @ObservationIgnored private var requesting = false
    @ObservationIgnored private var lastRequest: Date?
    @ObservationIgnored private var lastFallback: Date?
    @ObservationIgnored private var lastLocation: CLLocation?
    @ObservationIgnored private var hasIntroduced = false
    /// 使用者自己按了「開始」：不再導航
    @ObservationIgnored private var stopped = false

    init(target: CLLocationCoordinate2D) {
        self.target = target
    }

    func stop() {
        stopped = true
        route = nil
        currentInstruction = nil
    }

    func update(with location: CLLocation, now: Date = .now) {
        guard !arrived, !stopped else { return }
        lastLocation = location
        let d = location.distance(from: CLLocation(latitude: target.latitude, longitude: target.longitude))
        distanceToTarget = d
        if d <= Self.arrivalRadius {
            arrived = true
            route = nil
            currentInstruction = nil
            speak("已到達第 1 筆起點，開始記錄。")
            return
        }

        guard let route else {
            requestRoute(from: location, now: now)
            fallbackHint(from: location, distance: d, now: now)
            return
        }

        // 目前走在步行路線的哪一步：離哪一步的線最近
        let steps = route.steps
        var current = 0, nearest = Double.infinity
        for (i, s) in steps.enumerated() {
            let dist = Self.distance(from: location.coordinate, to: s.polyline)
            if dist < nearest { nearest = dist; current = i }
        }
        if nearest > Self.rerouteDistance {
            requestRoute(from: location, now: now)
            return
        }
        // 快到下一步的起點就念出來；每一步只念一次
        let upcoming = current + 1
        if upcoming < steps.count, !announcedSteps.contains(upcoming),
           let start = steps[upcoming].polyline.coordinates.first,
           location.distance(from: CLLocation(latitude: start.latitude, longitude: start.longitude)) <= Self.stepLead {
            announcedSteps.insert(upcoming)
            let text = steps[upcoming].instructions
            if !text.isEmpty {
                currentInstruction = text
                speak(text)
            }
        }
    }

    private func requestRoute(from location: CLLocation, now: Date) {
        guard !requesting, lastRequest.map({ now.timeIntervalSince($0) >= Self.minRerouteInterval }) ?? true else { return }
        requesting = true
        lastRequest = now
        let isReroute = route != nil || hasIntroduced
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: target))
        request.transportType = .walking
        Task {
            defer { requesting = false }
            guard let r = try? await MKDirections(request: request).calculate().routes.first, !arrived, !stopped else { return }
            route = r
            announcedSteps = []
            hasIntroduced = true
            // 第一步通常是「出發」，沒有指示；先把下一個轉彎一起說
            let firstTurn = r.steps.dropFirst().first { !$0.instructions.isEmpty }
            if let firstTurn, let i = r.steps.firstIndex(of: firstTurn) { announcedSteps.insert(i) }
            currentInstruction = firstTurn?.instructions
            let intro = isReroute ? "重新規劃路線。" : "開始導航到第 1 筆起點。"
            speak(intro + "步行約 \(Self.spokenDistance(r.distance))。" + (firstTurn.map { "\($0.instructions)。" } ?? ""))
        }
    }

    /// 還沒有步行路線：每隔一段時間說一次起點在哪個方向、多遠
    private func fallbackHint(from location: CLLocation, distance: Double, now: Date) {
        guard lastFallback.map({ now.timeIntervalSince($0) >= Self.fallbackInterval }) ?? true else { return }
        lastFallback = now
        let dir = Self.compass(from: location.coordinate, to: target)
        currentInstruction = "起點在\(dir)方 \(Int(distance)) 公尺"
        // 第一次先等一下步行路線，拿得到就不必說這句
        if lastRequest.map({ now.timeIntervalSince($0) < 3 }) ?? false { return }
        speak("第 1 筆起點在\(dir)方，約 \(Self.spokenDistance(distance))。")
    }

    nonisolated static func spokenDistance(_ m: Double) -> String {
        m >= 1000 ? String(format: "%.1f 公里", m / 1000) : "\(Int((m / 10).rounded()) * 10) 公尺"
    }

    nonisolated static func compass(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> String {
        let dLon = (b.longitude - a.longitude) * cos(a.latitude * .pi / 180)
        let dLat = b.latitude - a.latitude
        var deg = atan2(dLon, dLat) * 180 / .pi
        if deg < 0 { deg += 360 }
        let names = ["北", "東北", "東", "東南", "南", "西南", "西", "西北"]
        return names[Int(((deg + 22.5) / 45).rounded(.down)) % 8]
    }

    /// 一點到折線的距離（公尺）
    nonisolated static func distance(from c: CLLocationCoordinate2D, to polyline: MKPolyline) -> Double {
        let p = MKMapPoint(c)
        let pts = polyline.points()
        let n = polyline.pointCount
        guard n > 0 else { return .infinity }
        var best = p.distance(to: pts[0])
        for i in 0..<max(0, n - 1) {
            let a = pts[i], b = pts[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let len2 = dx * dx + dy * dy
            let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
            best = min(best, p.distance(to: MKMapPoint(x: a.x + dx * t, y: a.y + dy * t)))
        }
        return best
    }
}

extension MKPolyline {
    var coordinates: [CLLocationCoordinate2D] {
        var out = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: pointCount)
        getCoordinates(&out, range: NSRange(location: 0, length: pointCount))
        return out
    }
}
