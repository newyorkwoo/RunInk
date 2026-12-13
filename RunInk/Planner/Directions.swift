import Foundation
import simd

/// 把節點路徑轉成「左轉，沿 XX 路跑 300 m（往東南）」的逐段說明。
enum Directions {
    private struct Segment {
        var name: String
        var length: Double
        var startBearing: Double
        var endBearing: Double
    }

    static func steps(for path: [Int], in graph: RoadGraph) -> [RouteStep] {
        guard path.count > 1 else { return [] }
        var segs: [Segment] = []
        for i in 0..<(path.count - 1) {
            guard let e = graph.edge(from: path[i], to: path[i + 1]) else { continue }
            let b = bearing(graph.points[path[i]], graph.points[path[i + 1]])
            let name = graph.name(of: e).isEmpty ? "無名道路" : graph.name(of: e)
            if var last = segs.last, last.name == name, abs(turn(from: last.endBearing, to: b)) < 50 {
                last.length += e.length
                last.endBearing = b
                segs[segs.count - 1] = last
            } else if var last = segs.last, e.length < 15, abs(turn(from: last.endBearing, to: b)) < 30 {
                // 很短又幾乎直行的小段，併入前一段
                last.length += e.length
                segs[segs.count - 1] = last
            } else {
                segs.append(Segment(name: name, length: e.length, startBearing: b, endBearing: b))
            }
        }
        var out: [RouteStep] = []
        var start = 0.0
        for (i, s) in segs.enumerated() {
            let action: String
            if i == 0 {
                action = "往\(compass(s.startBearing))出發"
            } else {
                let t = turn(from: segs[i - 1].endBearing, to: s.startBearing)
                if abs(t) < 30 { action = "直行" }
                else if abs(t) > 150 { action = "迴轉折返" }
                else { action = t > 0 ? "右轉" : "左轉" }
            }
            let meters = Int(s.length.rounded())
            out.append(RouteStep(instruction: "\(action)，沿\(s.name)跑 \(meters) m（往\(compass(s.startBearing))）",
                                 distance: s.length,
                                 start: start,
                                 speech: "\(action)，沿\(s.name)跑 \(meters) 公尺"))
            start += s.length
        }
        return out
    }

    /// 方位角：0 = 北，90 = 東
    private static func bearing(_ a: XY, _ b: XY) -> Double {
        let d = b - a
        var deg = atan2(d.x, d.y) * 180 / .pi
        if deg < 0 { deg += 360 }
        return deg
    }

    /// 正值 = 右轉
    private static func turn(from a: Double, to b: Double) -> Double {
        var d = (b - a).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return d
    }

    private static func compass(_ b: Double) -> String {
        let names = ["北", "東北", "東", "東南", "南", "西南", "西", "西北"]
        return names[Int(((b + 22.5) / 45).rounded(.down)) % 8]
    }
}
