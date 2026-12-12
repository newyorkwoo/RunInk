import Foundation
import CoreLocation
import simd

struct RoadEdge {
    let to: Int
    let length: Double
    /// 不適合跑步的路加重成本（大馬路、產業道路…），1 = 一般道路。
    let penalty: Double
    let nameID: Int
}

/// 來自地圖資料的一條路（已通過私人道路等篩選）。
struct RawWay {
    let nodeIDs: [Int64]
    let penalty: Double
    let name: String
}

/// 可跑步的路網。節點 = 道路上的點，邊 = 相鄰點之間的路段。
final class RoadGraph {
    let projection: LocalProjection
    private(set) var points: [XY] = []
    private(set) var adjacency: [[RoadEdge]] = []
    private(set) var names: [String] = [""]
    /// 地圖資料的範圍（經緯度），用來判斷是否需要重新下載。
    let south: Double, west: Double, north: Double, east: Double

    var nodeCount: Int { points.count }
    var edgeCount: Int { adjacency.reduce(0) { $0 + $1.count } / 2 }

    /// - Parameter clipMargin: 只保留和「資料範圍外擴這麼多公尺」有重疊的路段。
    ///   Overpass 會回傳整條道路（可能延伸到範圍外好幾公里），不裁掉的話距離場會大很多。
    init(projection: LocalProjection,
         nodes: [Int64: CLLocationCoordinate2D],
         ways: [RawWay],
         bounds: (south: Double, west: Double, north: Double, east: Double),
         clipMargin: Double = 300) {
        self.projection = projection
        south = bounds.south
        west = bounds.west
        north = bounds.north
        east = bounds.east

        let clipLo = projection.xy(CLLocationCoordinate2D(latitude: bounds.south, longitude: bounds.west)) - XY(clipMargin, clipMargin)
        let clipHi = projection.xy(CLLocationCoordinate2D(latitude: bounds.north, longitude: bounds.east)) + XY(clipMargin, clipMargin)
        /// 路段的外框和裁切範圍有重疊就保留（路段兩端都在外面、但從範圍中間穿過的長路段也會留下）
        func keepSegment(_ a: XY, _ b: XY) -> Bool {
            let lo = simd_min(a, b), hi = simd_max(a, b)
            return hi.x >= clipLo.x && lo.x <= clipHi.x && hi.y >= clipLo.y && lo.y <= clipHi.y
        }

        var index: [Int64: Int] = [:]
        var pts: [XY] = []
        var adj: [[RoadEdge]] = []
        var nameIndex: [String: Int] = ["": 0]
        var nameList: [String] = [""]

        func nodeIndex(_ id: Int64, _ p: XY) -> Int {
            if let i = index[id] { return i }
            let i = pts.count
            index[id] = i
            pts.append(p)
            adj.append([])
            return i
        }

        for way in ways {
            let nameID: Int
            if let n = nameIndex[way.name] { nameID = n } else {
                nameID = nameList.count
                nameIndex[way.name] = nameID
                nameList.append(way.name)
            }
            var prev: (id: Int64, p: XY)? = nil
            for id in way.nodeIDs {
                guard let c = nodes[id] else { prev = nil; continue }
                let cur = (id: id, p: projection.xy(c))
                defer { prev = cur }
                guard let pv = prev, pv.id != cur.id, keepSegment(pv.p, cur.p) else { continue }
                let a = nodeIndex(pv.id, pv.p), b = nodeIndex(cur.id, cur.p)
                if !adj[a].contains(where: { $0.to == b }) {
                    let len = simd_distance(pts[a], pts[b])
                    adj[a].append(RoadEdge(to: b, length: len, penalty: way.penalty, nameID: nameID))
                    adj[b].append(RoadEdge(to: a, length: len, penalty: way.penalty, nameID: nameID))
                }
            }
        }

        // 只保留最大的連通路網，避免規劃到走不過去的孤立路段。
        var comp = [Int](repeating: -1, count: pts.count)
        var bestComp = -1, bestSize = 0, c = 0
        for s in 0..<pts.count where comp[s] == -1 && !adj[s].isEmpty {
            var queue = [s]; comp[s] = c; var head = 0
            while head < queue.count {
                let v = queue[head]; head += 1
                for e in adj[v] where comp[e.to] == -1 { comp[e.to] = c; queue.append(e.to) }
            }
            if queue.count > bestSize { bestSize = queue.count; bestComp = c }
            c += 1
        }
        var remap = [Int](repeating: -1, count: pts.count)
        for i in 0..<pts.count where comp[i] == bestComp {
            remap[i] = points.count
            points.append(pts[i])
        }
        adjacency = [[RoadEdge]](repeating: [], count: points.count)
        for i in 0..<pts.count where remap[i] >= 0 {
            adjacency[remap[i]] = adj[i].map {
                RoadEdge(to: remap[$0.to], length: $0.length, penalty: $0.penalty, nameID: $0.nameID)
            }
        }
        names = nameList
    }

    func coordinate(of node: Int) -> CLLocationCoordinate2D { projection.coordinate(points[node]) }

    func edge(from a: Int, to b: Int) -> RoadEdge? { adjacency[a].first { $0.to == b } }

    func name(of edge: RoadEdge) -> String { names[edge.nameID] }

    func pathLength(_ path: [Int]) -> Double {
        guard path.count > 1 else { return 0 }
        var total = 0.0
        for i in 0..<(path.count - 1) { total += edge(from: path[i], to: path[i + 1])?.length ?? 0 }
        return total
    }

    func contains(_ c: CLLocationCoordinate2D) -> Bool {
        c.latitude >= south && c.latitude <= north && c.longitude >= west && c.longitude <= east
    }
}

/// 簡單的網格空間索引：找最近的節點。
struct SpatialGrid {
    private let cell: Double
    private var buckets: [Int64: [Int]] = [:]
    private let points: [XY]

    init(points: [XY], indices: [Int], cell: Double = 50) {
        self.points = points
        self.cell = cell
        for i in indices {
            buckets[key(points[i]), default: []].append(i)
        }
    }

    private func cellOf(_ p: XY) -> (Int, Int) { (Int(floor(p.x / cell)), Int(floor(p.y / cell))) }
    private func key(_ p: XY) -> Int64 { let (x, y) = cellOf(p); return key(x, y) }
    private func key(_ x: Int, _ y: Int) -> Int64 { (Int64(x) << 32) ^ Int64(UInt32(bitPattern: Int32(truncatingIfNeeded: y))) }

    func nearest(to p: XY, maxRadius: Double = 2_000) -> Int? {
        let (cx, cy) = cellOf(p)
        var best: Int? = nil
        var bestD = Double.infinity
        let maxRing = Int(maxRadius / cell) + 1
        for r in 0...maxRing {
            for x in (cx - r)...(cx + r) {
                for y in (cy - r)...(cy + r) where abs(x - cx) == r || abs(y - cy) == r {
                    guard let list = buckets[key(x, y)] else { continue }
                    for i in list {
                        let d = simd_distance(points[i], p)
                        if d < bestD { bestD = d; best = i }
                    }
                }
            }
            if best != nil && bestD <= Double(r) * cell { break }
        }
        return best
    }
}

/// 「離最近道路有多遠」的距離場（10 公尺一格），用來快速評估字形貼合度。
struct DistanceField {
    let origin: XY
    let resolution: Double
    let width: Int
    let height: Int
    private var d: [Float]
    static let cap: Double = 100

    init(graph: RoadGraph, resolution: Double = 10, margin: Double = 300) {
        var minP = XY(.infinity, .infinity), maxP = XY(-.infinity, -.infinity)
        for p in graph.points { minP = simd_min(minP, p); maxP = simd_max(maxP, p) }
        if graph.points.isEmpty { minP = XY(0, 0); maxP = XY(1, 1) }
        let org = minP - XY(margin, margin)
        origin = org
        self.resolution = resolution
        let w = Int((maxP.x - minP.x + 2 * margin) / resolution) + 1
        let h = Int((maxP.y - minP.y + 2 * margin) / resolution) + 1
        width = w
        height = h
        var f = [Float](repeating: Float(1e6), count: w * h)
        func mark(_ p: XY) {
            let ix = Int((p.x - org.x) / resolution), iy = Int((p.y - org.y) / resolution)
            if ix >= 0, iy >= 0, ix < w, iy < h { f[iy * w + ix] = 0 }
        }
        for a in 0..<graph.nodeCount {
            for e in graph.adjacency[a] where e.to > a {
                for p in Geometry.densify([graph.points[a], graph.points[e.to]], step: resolution / 2) { mark(p) }
            }
        }
        // 兩次掃描的 chamfer 距離轉換（近似歐氏距離）
        let s = Float(resolution), dg = Float(resolution * 2.0.squareRoot())
        for y in 0..<h {
            for x in 0..<w {
                var v = f[y * w + x]
                if x > 0 { v = min(v, f[y * w + x - 1] + s) }
                if y > 0 {
                    v = min(v, f[(y - 1) * w + x] + s)
                    if x > 0 { v = min(v, f[(y - 1) * w + x - 1] + dg) }
                    if x < w - 1 { v = min(v, f[(y - 1) * w + x + 1] + dg) }
                }
                f[y * w + x] = v
            }
        }
        for y in stride(from: h - 1, through: 0, by: -1) {
            for x in stride(from: w - 1, through: 0, by: -1) {
                var v = f[y * w + x]
                if x < w - 1 { v = min(v, f[y * w + x + 1] + s) }
                if y < h - 1 {
                    v = min(v, f[(y + 1) * w + x] + s)
                    if x < w - 1 { v = min(v, f[(y + 1) * w + x + 1] + dg) }
                    if x > 0 { v = min(v, f[(y + 1) * w + x - 1] + dg) }
                }
                f[y * w + x] = v
            }
        }
        d = f
    }

    @inline(__always)
    func value(at p: XY) -> Double {
        let ix = Int((p.x - origin.x) / resolution), iy = Int((p.y - origin.y) / resolution)
        guard ix >= 0, iy >= 0, ix < width, iy < height else { return Self.cap }
        return min(Double(d[iy * width + ix]), Self.cap)
    }
}

/// A* 最短路徑。成本函數由呼叫者決定（例如：偏離目標字形越遠越貴）。
struct Router {
    let graph: RoadGraph

    func shortestPath(from s: Int, to t: Int, cost: (Int, RoadEdge) -> Double) -> [Int]? {
        if s == t { return [s] }
        let n = graph.nodeCount
        var dist = [Double](repeating: .infinity, count: n)
        var prev = [Int](repeating: -1, count: n)
        var closed = [Bool](repeating: false, count: n)
        var heap = MinHeap()
        let target = graph.points[t]
        dist[s] = 0
        heap.push(simd_distance(graph.points[s], target), s)
        while let item = heap.pop() {
            let v = item.1
            if closed[v] { continue }
            if v == t { break }
            closed[v] = true
            for e in graph.adjacency[v] where !closed[e.to] {
                let nd = dist[v] + cost(v, e)
                if nd < dist[e.to] {
                    dist[e.to] = nd
                    prev[e.to] = v
                    // 成本永遠 ≥ 路段長度，所以直線距離是可採納的啟發值
                    heap.push(nd + simd_distance(graph.points[e.to], target), e.to)
                }
            }
        }
        guard dist[t].isFinite else { return nil }
        var path = [t]
        var cur = t
        while cur != s { cur = prev[cur]; path.append(cur) }
        return path.reversed()
    }
}

struct MinHeap {
    private var items: [(Double, Int)] = []

    mutating func push(_ key: Double, _ value: Int) {
        items.append((key, value))
        var i = items.count - 1
        while i > 0 {
            let p = (i - 1) / 2
            if items[p].0 <= items[i].0 { break }
            items.swapAt(p, i); i = p
        }
    }

    mutating func pop() -> (Double, Int)? {
        guard !items.isEmpty else { return nil }
        let top = items[0]
        let last = items.removeLast()
        if !items.isEmpty {
            items[0] = last
            var i = 0
            while true {
                let l = 2 * i + 1, r = l + 1
                var m = i
                if l < items.count && items[l].0 < items[m].0 { m = l }
                if r < items.count && items[r].0 < items[m].0 { m = r }
                if m == i { break }
                items.swapAt(m, i); i = m
            }
        }
        return top
    }
}
