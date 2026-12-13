import Foundation
import CoreLocation

/// 依跑步順序把整條路線（手繪的筆畫和中間的移動段）接成一條，
/// 用來在地圖上「播放」：跑到某個距離時，哪些路段已經跑過、人在哪裡。
struct RouteProgress {
    struct LegPath {
        let index: Int
        let kind: PlannedRoute.Leg.Kind
        let coordinates: [CLLocationCoordinate2D]
        /// cumulative[i] = 從路線起點跑到 coordinates[i] 的距離（公尺）
        let cumulative: [Double]
        var start: Double { cumulative.first ?? 0 }
        var end: Double { cumulative.last ?? 0 }
    }

    /// 已經跑過的一段（最後一段可能只跑了一部分）
    struct Revealed: Identifiable {
        let id: Int
        let kind: PlannedRoute.Leg.Kind
        let coordinates: [CLLocationCoordinate2D]
    }

    let legs: [LegPath]
    let total: Double

    init(route: PlannedRoute) {
        var legs: [LegPath] = []
        var d = 0.0
        for (i, leg) in route.legs.enumerated() where !leg.coordinates.isEmpty {
            var cum: [Double] = []
            var prev: CLLocationCoordinate2D?
            for c in leg.coordinates {
                if let p = prev { d += Self.distance(p, c) }
                cum.append(d)
                prev = c
            }
            legs.append(LegPath(index: i, kind: leg.kind, coordinates: leg.coordinates, cumulative: cum))
        }
        self.legs = legs
        total = d
    }

    /// 跑到 distance 公尺時已經跑過的路段，依順序排列。
    func revealed(at distance: Double) -> [Revealed] {
        var out: [Revealed] = []
        for leg in legs {
            if distance >= leg.end {
                out.append(Revealed(id: leg.index, kind: leg.kind, coordinates: leg.coordinates))
                continue
            }
            if distance > leg.start, let i = leg.cumulative.lastIndex(where: { $0 <= distance }) {
                var coords = Array(leg.coordinates[...i])
                if i + 1 < leg.coordinates.count {
                    coords.append(interpolate(leg, i, distance))
                }
                out.append(Revealed(id: leg.index, kind: leg.kind, coordinates: coords))
            }
            break
        }
        return out
    }

    /// 跑到 distance 公尺時人所在的位置，以及正在跑的那一段。
    func position(at distance: Double) -> (coordinate: CLLocationCoordinate2D, kind: PlannedRoute.Leg.Kind)? {
        guard let first = legs.first else { return nil }
        let d = min(max(distance, 0), total)
        let leg = legs.first { d <= $0.end } ?? legs.last ?? first
        guard let i = leg.cumulative.lastIndex(where: { $0 <= d }) else { return (leg.coordinates[0], leg.kind) }
        if i + 1 >= leg.coordinates.count { return (leg.coordinates[i], leg.kind) }
        return (interpolate(leg, i, d), leg.kind)
    }

    private func interpolate(_ leg: LegPath, _ i: Int, _ d: Double) -> CLLocationCoordinate2D {
        let a = leg.coordinates[i], b = leg.coordinates[i + 1]
        let span = leg.cumulative[i + 1] - leg.cumulative[i]
        let t = span > 0 ? (d - leg.cumulative[i]) / span : 0
        return CLLocationCoordinate2D(latitude: a.latitude + (b.latitude - a.latitude) * t,
                                      longitude: a.longitude + (b.longitude - a.longitude) * t)
    }

    static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }
}
