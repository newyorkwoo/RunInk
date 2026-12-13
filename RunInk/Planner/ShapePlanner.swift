import Foundation
import CoreLocation
import simd

enum PlannerError: LocalizedError, Equatable {
    case unsupportedCharacter(Character)
    case emptyText
    case noRoads
    case noRoute
    case doesNotFit
    case viewTooSmall

    var errorDescription: String? {
        switch self {
        case .unsupportedCharacter(let c): return "目前不支援「\(c)」。可用字元：\(StrokeFont.supportedCharacters)。其他圖形請用手繪模式。"
        case .emptyText: return "請輸入要跑出來的文字。"
        case .noRoads: return "這個區域找不到可以跑步的道路。"
        case .noRoute: return "找不到適合的路線，試試換個區域、把地圖拉大一點，或改變字的大小。"
        case .doesNotFit: return "目前的地圖畫面放不下這段文字。請把地圖縮小（拉遠）一點，或改選比較小的字。"
        case .viewTooSmall: return "選定的畫面太小，字會小到跑不出形狀。請把地圖拉遠一點再規劃。"
        }
    }
}

enum ShapeSize: String, CaseIterable, Identifiable {
    case small, medium, large
    var id: String { rawValue }
    var label: String {
        switch self {
        case .small: return "小"
        case .medium: return "中"
        case .large: return "大"
        }
    }
    /// 字高佔「選定畫面放得下的最大字高」的比例。字會填滿使用者選的畫面，
    /// 所以想要字大一點、筆畫清楚，就把地圖拉遠框大一點的範圍。
    var fillFractions: [Double] {
        switch self {
        case .small: return [0.45, 0.55, 0.65]
        case .medium: return [0.65, 0.75, 0.85]
        case .large: return [0.8, 0.9, 1.0]
        }
    }
}

struct PlannerOptions {
    var size: ShapeSize = .medium
    /// 字的上方朝哪個方位（度，0 = 北、90 = 東），也就是地圖畫面上方的方向。
    /// 範圍（regionHalfSize）也是沿著這個方向的畫面座標。
    var heading = 0.0
    /// 允許整組字在 heading 左右 45° 內旋轉去配合道路方向（多數地方道路不是正南北向，建議開啟）
    var allowRotation = true
    var letterSpacing = 0.35
    var candidateCount = 3
}

/// 規劃核心：
/// 1. 文字 → 單筆畫字形
/// 2. 在區域內搜尋位置／大小／角度，讓字形最貼近道路（以「最差那個字」評分，避免某個字很亂）
/// 3. 每個字再各自微調位置與寬高，去配合當地道路的間距
/// 4. 轉角對齊路口，用「偏離字形越遠越貴」的成本找路
/// 5. 刪掉不必要的折返；判斷移動段是否與字重疊（不用暫停）
final class ShapePlanner {
    let graph: RoadGraph
    private let field: DistanceField
    private let router: Router
    private let anchors: SpatialGrid

    init(graph: RoadGraph) {
        self.graph = graph
        field = DistanceField(graph: graph)
        router = Router(graph: graph)
        // 轉角只對齊到路口或道路端點，不會停在一條路的中間
        let anchorNodes = (0..<graph.nodeCount).filter { graph.adjacency[$0].count != 2 }
        anchors = SpatialGrid(points: graph.points, indices: anchorNodes)
    }

    // MARK: - 文字模式

    private struct LaidGlyph {
        let label: String
        let def: GlyphDef
        let offset: Double
    }

    private struct GlyphAdjust {
        var du = 0.0, dv = 0.0, sw = 1.0, sh = 1.0
    }

    private struct Placement {
        var center: XY
        var height: Double
        var rotation: Double
        var adjust: [GlyphAdjust]
    }

    /// - Parameters:
    ///   - regionCenter: 使用者選定的地圖畫面（看得到的部分）的中心
    ///   - regionHalfSize: 畫面的半寬、半高（公尺，沿著畫面方向）。整組字都會排在這個範圍內。
    func planText(_ text: String,
                  regionCenter: CLLocationCoordinate2D,
                  regionHalfSize: XY,
                  options: PlannerOptions,
                  progress: @escaping (Double) -> Void) throws -> [PlannedRoute] {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { throw PlannerError.emptyText }
        guard graph.nodeCount > 0 else { throw PlannerError.noRoads }

        // 排版
        var glyphs: [LaidGlyph] = []
        var x = 0.0
        for ch in trimmed {
            guard let def = StrokeFont.glyph(for: ch) else { throw PlannerError.unsupportedCharacter(ch) }
            if !def.strokes.isEmpty { glyphs.append(LaidGlyph(label: String(ch), def: def, offset: x)) }
            x += def.width + options.letterSpacing
        }
        let totalWidth = x - options.letterSpacing
        guard !glyphs.isEmpty else { throw PlannerError.emptyText }

        let center = graph.projection.xy(regionCenter)
        // 畫面座標 → 平面座標的旋轉角（逆時針為正）：方位 heading 朝上 = 逆時針轉 -heading
        let screenRotation = -options.heading * .pi / 180
        let rotations: [Double] = options.allowRotation
            ? stride(from: -45.0, through: 45.0, by: 5).map { screenRotation + $0 * .pi / 180 }
            : [screenRotation]

        // 每個字的取樣點（單位座標），評分用
        func unitSamples(height: Double) -> [[XY]] {
            let step = 20.0 / height
            return glyphs.map { g in g.def.strokes.flatMap { Geometry.densify($0, step: step) } }
        }

        func textFrame(_ g: Int, _ p: XY, _ pl: Placement) -> XY {
            let a = pl.adjust[g]
            return XY((glyphs[g].offset - totalWidth / 2) * pl.height + a.du + p.x * pl.height * a.sw,
                      (p.y - 0.5) * pl.height * a.sh + a.dv)
        }

        func world(_ g: Int, _ p: XY, _ pl: Placement) -> XY {
            pl.center + Geometry.rotate(textFrame(g, p, pl), by: pl.rotation)
        }

        var samplesCache: [Double: [[XY]]] = [:]
        func samples(_ h: Double) -> [[XY]] {
            if let s = samplesCache[h] { return s }
            let s = unitSamples(height: h); samplesCache[h] = s; return s
        }

        func glyphFit(_ g: Int, _ pl: Placement) -> Double {
            let pts = samples(pl.height)[g]
            var sum = 0.0
            for p in pts { let d = field.value(at: world(g, p, pl)); sum += d * d }
            return (sum / Double(max(1, pts.count))).squareRoot()
        }

        func fit(_ pl: Placement) -> Double {
            var worst = 0.0
            for g in glyphs.indices { worst = max(worst, glyphFit(g, pl)) }
            return worst
        }

        let neutral = [GlyphAdjust](repeating: GlyphAdjust(), count: glyphs.count)

        /// 平面座標 → 畫面座標（相對畫面中心，x 往畫面右、y 往畫面上）
        func toScreen(_ p: XY) -> XY { Geometry.rotate(p - center, by: -screenRotation) }
        func inView(_ q: XY) -> Bool { abs(q.x) <= regionHalfSize.x + 1 && abs(q.y) <= regionHalfSize.y + 1 }
        /// 這個字整個都在選定的畫面內
        func glyphInView(_ g: Int, _ pl: Placement) -> Bool {
            samples(pl.height)[g].allSatisfy { inView(toScreen(world(g, $0, pl))) }
        }
        func allInView(_ pl: Placement) -> Bool { glyphs.indices.allSatisfy { glyphInView($0, pl) } }

        /// lo…hi 之間每隔 step 取一點；範圍比 step 小時取中間
        func positions(_ lo: Double, _ hi: Double, _ step: Double) -> [Double] {
            hi - lo < step ? [(lo + hi) / 2] : Array(stride(from: lo, through: hi, by: step))
        }

        // 字高跟著選定的畫面：整組字（寬 totalWidth × 高 1）放得下的最大字高，再乘上大小比例
        let maxHeight = min(2 * regionHalfSize.y, 2 * regionHalfSize.x / max(totalWidth, 0.1))
        let heights = options.size.fillFractions.map { $0 * maxHeight }.filter { $0 >= Self.minLetterHeight }
        guard !heights.isEmpty else { throw PlannerError.viewTooSmall }

        // 1) 粗略搜尋
        var coarse: [(Double, Placement)] = []
        var anyFits = false
        let stepXY = max(50, min(regionHalfSize.x, regionHalfSize.y) / 20)
        let total = Double(heights.count * rotations.count)
        var done = 0.0
        for h in heights {
            let unit = samples(h)
            for rot in rotations {
                try Task.checkCancellation()
                // 字形取樣點相對中心的位移只跟 (h, rot) 有關，先算好
                let base = Placement(center: XY(0, 0), height: h, rotation: rot, adjust: neutral)
                let rel: [[XY]] = glyphs.indices.map { g in unit[g].map { world(g, $0, base) } }
                // 整組字在畫面座標的外框 → 字的中心可以放的範圍（整組字都要在畫面內）
                var lo = XY(Double.infinity, .infinity), hi = XY(-Double.infinity, -.infinity)
                for p in rel.joined() {
                    let q = Geometry.rotate(p, by: -screenRotation)
                    lo = simd_min(lo, q); hi = simd_max(hi, q)
                }
                let xMin = -regionHalfSize.x - lo.x, xMax = regionHalfSize.x - hi.x
                let yMin = -regionHalfSize.y - lo.y, yMax = regionHalfSize.y - hi.y
                done += 1
                progress(0.6 * done / total)
                guard xMin <= xMax, yMin <= yMax else { continue }   // 這個大小／角度放不下
                anyFits = true
                for cx in positions(xMin, xMax, stepXY) {
                    for cy in positions(yMin, yMax, stepXY) {
                        let c = center + Geometry.rotate(XY(cx, cy), by: screenRotation)
                        var worst = 0.0
                        for g in rel.indices {
                            var sum = 0.0
                            for p in rel[g] { let d = field.value(at: c + p); sum += d * d }
                            worst = max(worst, (sum / Double(max(1, rel[g].count))).squareRoot())
                            if worst > 60 { break }
                        }
                        if worst < 60 { coarse.append((worst, Placement(center: c, height: h, rotation: rot, adjust: neutral))) }
                    }
                }
            }
        }
        guard anyFits else { throw PlannerError.doesNotFit }
        guard !coarse.isEmpty else { throw PlannerError.noRoute }
        coarse.sort { $0.0 < $1.0 }

        // 挑出彼此不同的候選
        var seeds: [Placement] = []
        for (_, pl) in coarse.prefix(400) {
            let similar = seeds.contains { s in
                simd_distance(s.center, pl.center) < 0.5 * max(s.height, pl.height)
                    && abs(s.rotation - pl.rotation) < 12 * .pi / 180
            }
            if !similar { seeds.append(pl) }
            if seeds.count >= max(6, options.candidateCount * 2) { break }
        }

        // 2) 局部微調整組字 3) 每個字各自微調 4) 實際找路
        var results: [PlannedRoute] = []
        for (i, seed) in seeds.enumerated() {
            try Task.checkCancellation()
            var best = seed
            var bestFit = fit(best)
            var improved = true
            while improved {
                improved = false
                for d in [XY(20, 0), XY(-20, 0), XY(0, 20), XY(0, -20)] {
                    var p = best; p.center += d
                    let f = fit(p); if f < bestFit && allInView(p) { best = p; bestFit = f; improved = true }
                }
                if options.allowRotation {
                    for dr in [-1.5, 1.5] {
                        var p = best; p.rotation += dr * .pi / 180
                        let f = fit(p); if f < bestFit && allInView(p) { best = p; bestFit = f; improved = true }
                    }
                }
                for dh in [-0.05, 0.05] {
                    var p = best; p.height *= 1 + dh
                    let f = fit(p); if f < bestFit && allInView(p) { best = p; bestFit = f; improved = true }
                }
            }

            // 每個字獨立微調，但字與字之間保持間隔
            let minGap = 0.12 * best.height
            func interval(_ g: Int, _ a: GlyphAdjust) -> (Double, Double) {
                let x0 = (glyphs[g].offset - totalWidth / 2) * best.height + a.du
                return (x0, x0 + glyphs[g].def.width * best.height * a.sw)
            }
            for g in glyphs.indices {
                var bestAdj = best.adjust[g]
                var bestG = glyphFit(g, best)
                for du in stride(from: -0.2, through: 0.2, by: 0.04) {
                    for dv in stride(from: -0.15, through: 0.15, by: 0.03) {
                        for sw in [0.7, 0.85, 1.0, 1.15, 1.3] {
                            for sh in [0.85, 1.0, 1.1] {
                                let a = GlyphAdjust(du: du * best.height, dv: dv * best.height, sw: sw, sh: sh)
                                let iv = interval(g, a)
                                if g > 0 && iv.0 - interval(g - 1, best.adjust[g - 1]).1 < minGap { continue }
                                if g < glyphs.count - 1 && interval(g + 1, best.adjust[g + 1]).0 - iv.1 < minGap { continue }
                                var p = best; p.adjust[g] = a
                                let f = glyphFit(g, p)
                                if f < bestG && glyphInView(g, p) { bestG = f; bestAdj = a }
                            }
                        }
                    }
                }
                best.adjust[g] = bestAdj
            }

            // 轉成實際座標的目標形狀，交給找路
            var targets: [(label: String, glyph: Int, stroke: [XY])] = []
            for g in glyphs.indices {
                for s in glyphs[g].def.strokes {
                    targets.append((glyphs[g].label, g, s.map { world(g, $0, best) }))
                }
            }
            if var route = routeTargets(targets, title: trimmed, spurTolerance: 0.2 * best.height) {
                route.letterHeight = best.height
                route.rotationDegrees = Self.normalizedDegrees(-best.rotation * 180 / .pi)
                results.append(route)
            }
            progress(0.6 + 0.4 * Double(i + 1) / Double(seeds.count))
        }
        guard !results.isEmpty else { throw PlannerError.noRoute }
        return Array(results.sorted { $0.score < $1.score }.prefix(options.candidateCount))
    }

    /// 字比這個還矮，道路的間距就畫不出字形（公尺）
    static let minLetterHeight = 150.0

    /// 換算到 0..<360
    static func normalizedDegrees(_ d: Double) -> Double {
        let r = d.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : r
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
                                    overlapsDrawing: total < 1 || overlap / total > 0.95))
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

        // 刪掉「去了又原路回來」的多餘折返，但保留字形本身需要的（尖端靠近字形轉角）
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
