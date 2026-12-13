import Foundation
import CoreLocation
import simd

enum PlannerError: LocalizedError, Equatable {
    case noRoads
    case noRoute

    var errorDescription: String? {
        switch self {
        case .noRoads: return "這個區域找不到可以跑步的道路。"
        case .noRoute: return "找不到適合的路線，試試把圖形畫在道路比較多的地方，或畫大一點。"
        }
    }
}

/// 規劃核心：把手繪的筆畫貼到道路上。
/// 1. 筆畫簡化後，轉角對齊路口，用「偏離筆畫越遠越貴」的成本找路
/// 2. 刪掉不必要的折返；判斷筆畫之間的移動段是否與已畫的線重疊（不用暫停）
final class ShapePlanner {
    let graph: RoadGraph
    private let router: Router
    private let anchors: SpatialGrid

    init(graph: RoadGraph) {
        self.graph = graph
        router = Router(graph: graph)
        // 轉角只對齊到路口或道路端點，不會停在一條路的中間
        let anchorNodes = (0..<graph.nodeCount).filter { graph.adjacency[$0].count != 2 }
        anchors = SpatialGrid(points: graph.points, indices: anchorNodes)
    }

    // MARK: - 手繪模式

    /// 把客戶在地圖上畫的線條貼到道路上。
    func snapFreehand(_ strokes: [[CLLocationCoordinate2D]], simplifyTolerance: Double = 20) throws -> PlannedRoute {
        guard graph.nodeCount > 0 else { throw PlannerError.noRoads }
        var targets: [(label: String, glyph: Int, stroke: [XY])] = []
        for (i, s) in strokes.enumerated() where s.count > 1 {
            let pts = Geometry.simplify(s.map { graph.projection.xy($0) }, tolerance: simplifyTolerance)
            targets.append(("第 \(i + 1) 筆", i, pts))
        }
        guard !targets.isEmpty, let route = routeTargets(targets, title: "手繪圖形", spurTolerance: 60) else {
            throw PlannerError.noRoute
        }
        return route
    }

    /// 手繪時即時貼合：只把一筆貼到道路上（不算移動段、逐段路線），夠快可以邊畫邊算。
    /// 回傳貼好的經緯度；這一筆附近沒有路就回傳 nil。
    func snapStroke(_ stroke: [CLLocationCoordinate2D], simplifyTolerance: Double = 20) -> [CLLocationCoordinate2D]? {
        guard stroke.count > 1, graph.nodeCount > 0 else { return nil }
        let pts = Geometry.simplify(stroke.map { graph.projection.xy($0) }, tolerance: simplifyTolerance)
        guard let p = routeStroke(pts, spurTolerance: 60), p.count > 1 else { return nil }
        return p.map { graph.coordinate(of: $0) }
    }

    // MARK: - 找路

    private func routeTargets(_ input: [(label: String, glyph: Int, stroke: [XY])],
                              title: String,
                              spurTolerance: Double) -> PlannedRoute? {
        // 調整每一筆的起點／方向，讓上一筆的終點離下一筆的起點最近（減少移動段）
        var targets = input
        for k in 1..<max(1, targets.count) {
            let prevEnd = targets[k - 1].stroke.last!
            var s = targets[k].stroke
            let closed = s.count > 2 && simd_distance(s.first!, s.last!) < 1
            if closed {
                s.removeLast()
                let j = s.indices.min { simd_distance(s[$0], prevEnd) < simd_distance(s[$1], prevEnd) }!
                s = Array(s[j...] + s[..<j])
                s.append(s[0])
            } else if simd_distance(prevEnd, s.last!) < simd_distance(prevEnd, s.first!) {
                s.reverse()
            }
            targets[k].stroke = s
        }

        var paths: [[Int]] = []
        for t in targets {
            guard let p = routeStroke(t.stroke, spurTolerance: spurTolerance), p.count > 1 else { return nil }
            paths.append(p)
        }

        // 已經畫過的路段（不分方向）
        var drawn = Set<Int64>()
        func ekey(_ a: Int, _ b: Int) -> Int64 { Int64(min(a, b)) << 32 | Int64(max(a, b)) }
        for p in paths { for i in 0..<(p.count - 1) { drawn.insert(ekey(p[i], p[i + 1])) } }

        var strokes: [RoutedStroke] = []
        for (k, t) in targets.enumerated() {
            let p = paths[k]
            let pts = p.map { graph.points[$0] }
            let dense = Geometry.densify(t.stroke, step: 20)
            let devs = dense.map { Geometry.distance($0, toPolyline: pts) }
            strokes.append(RoutedStroke(
                label: t.label,
                glyphIndex: t.glyph,
                coordinates: p.map { graph.coordinate(of: $0) },
                length: graph.pathLength(p),
                meanDeviation: devs.reduce(0, +) / Double(max(1, devs.count)),
                maxDeviation: devs.max() ?? 0,
                steps: Directions.steps(for: p, in: graph)))
        }

        var transits: [Transit] = []
        for k in 0..<(paths.count - 1) {
            let a = paths[k].last!, b = paths[k + 1].first!
            let p = router.shortestPath(from: a, to: b) { _, e in e.length * e.penalty } ?? [a]
            var total = 0.0, overlap = 0.0
            if p.count > 1 {
                for i in 0..<(p.count - 1) {
                    let len = graph.edge(from: p[i], to: p[i + 1])?.length ?? 0
                    total += len
                    if drawn.contains(ekey(p[i], p[i + 1])) { overlap += len }
                }
            }
            transits.append(Transit(coordinates: p.map { graph.coordinate(of: $0) },
                                    length: total,
                                    overlapsDrawing: total < 1 || overlap / total > 0.95,
                                    steps: Directions.steps(for: p, in: graph)))
        }
        return PlannedRoute(title: title, strokes: strokes, transits: transits)
    }

    private func routeStroke(_ target: [XY], spurTolerance: Double) -> [Int]? {
        let snaps = target.compactMap { anchors.nearest(to: $0) }
        guard snaps.count == target.count else { return nil }
        var path: [Int] = []
        for i in 0..<(snaps.count - 1) {
            let a = snaps[i], b = snaps[i + 1]
            if a == b { continue }
            let leg = router.shortestPath(from: a, to: b) { [graph] from, e in
                let mid = (graph.points[from] + graph.points[e.to]) / 2
                let d = Geometry.distance(mid, toPolyline: target) / 45
                return e.length * e.penalty * min(8, 1 + d * d)
            }
            guard let leg else { return nil }
            path += path.isEmpty ? leg : Array(leg.dropFirst())
        }
        if path.isEmpty, let a = snaps.first { path = [a] }

        // 刪掉「去了又原路回來」的多餘折返，但保留圖形本身需要的（尖端靠近筆畫轉角）
        var changed = true
        while changed {
            changed = false
            var i = 1
            while i < path.count - 1 {
                if path[i - 1] == path[i + 1] {
                    let tip = graph.points[path[i]]
                    let intended = target.contains { simd_distance($0, tip) < spurTolerance }
                    if !intended {
                        path.removeSubrange(i...(i + 1))
                        changed = true
                        continue
                    }
                }
                i += 1
            }
        }
        return path
    }
}
