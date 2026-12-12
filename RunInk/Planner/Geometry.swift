import Foundation
import CoreLocation
import simd

/// 平面座標（公尺），以規劃區域中心為原點：x 往東、y 往北。
typealias XY = SIMD2<Double>

/// 把經緯度轉成以某中心點為原點的平面公尺座標（等距近似，幾公里範圍內誤差很小）。
struct LocalProjection {
    let lat0: Double
    let lon0: Double
    let kx: Double
    let ky: Double

    init(center: CLLocationCoordinate2D) {
        lat0 = center.latitude
        lon0 = center.longitude
        kx = cos(lat0 * .pi / 180) * 111_320.0
        ky = 110_540.0
    }

    func xy(_ c: CLLocationCoordinate2D) -> XY {
        XY((c.longitude - lon0) * kx, (c.latitude - lat0) * ky)
    }

    func coordinate(_ p: XY) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: lat0 + p.y / ky, longitude: lon0 + p.x / kx)
    }
}

enum Geometry {
    static func distance(_ p: XY, toSegment a: XY, _ b: XY) -> Double {
        let ab = b - a
        let l2 = simd_length_squared(ab)
        if l2 == 0 { return simd_distance(p, a) }
        let t = max(0, min(1, simd_dot(p - a, ab) / l2))
        return simd_distance(p, a + t * ab)
    }

    static func distance(_ p: XY, toPolyline line: [XY]) -> Double {
        guard line.count > 1 else { return line.first.map { simd_distance(p, $0) } ?? .infinity }
        var best = Double.infinity
        for i in 0..<(line.count - 1) {
            best = min(best, distance(p, toSegment: line[i], line[i + 1]))
        }
        return best
    }

    static func length(_ line: [XY]) -> Double {
        guard line.count > 1 else { return 0 }
        var total = 0.0
        for i in 0..<(line.count - 1) { total += simd_distance(line[i], line[i + 1]) }
        return total
    }

    /// 每隔 step 公尺取一點。
    static func densify(_ line: [XY], step: Double) -> [XY] {
        guard line.count > 1 else { return line }
        var out: [XY] = []
        for i in 0..<(line.count - 1) {
            let a = line[i], b = line[i + 1]
            let k = max(1, Int(simd_distance(a, b) / step))
            for j in 0..<k { out.append(a + (b - a) * (Double(j) / Double(k))) }
        }
        out.append(line[line.count - 1])
        return out
    }

    /// Douglas–Peucker 簡化：把手繪的抖動線條變成幾個轉角點。
    static func simplify(_ pts: [XY], tolerance: Double) -> [XY] {
        guard pts.count > 2 else { return pts }
        var keep = [Bool](repeating: false, count: pts.count)
        keep[0] = true
        keep[pts.count - 1] = true
        var stack: [(Int, Int)] = [(0, pts.count - 1)]
        while let range = stack.popLast() {
            let (s, e) = range
            var maxD = 0.0
            var idx = -1
            if e - s < 2 { continue }
            for i in (s + 1)..<e {
                let d = distance(pts[i], toSegment: pts[s], pts[e])
                if d > maxD { maxD = d; idx = i }
            }
            if maxD > tolerance, idx > 0 {
                keep[idx] = true
                stack.append((s, idx))
                stack.append((idx, e))
            }
        }
        return pts.enumerated().filter { keep[$0.offset] }.map { $0.element }
    }

    static func rotate(_ p: XY, by angle: Double) -> XY {
        let c = cos(angle), s = sin(angle)
        return XY(c * p.x - s * p.y, s * p.x + c * p.y)
    }
}
