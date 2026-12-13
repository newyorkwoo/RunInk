import Foundation
import CoreLocation

/// 一段「要畫出來」的路線：手繪的一筆。
struct RoutedStroke: Identifiable {
    let id = UUID()
    let label: String
    let glyphIndex: Int
    let coordinates: [CLLocationCoordinate2D]
    let length: Double
    /// 實際路線與理想形狀的平均／最大偏差（公尺）
    let meanDeviation: Double
    let maxDeviation: Double
    let steps: [RouteStep]
}

/// 兩段之間的移動段。
struct Transit: Identifiable {
    let id = UUID()
    let coordinates: [CLLocationCoordinate2D]
    let length: Double
    /// 這段完全跑在已畫的線上 → 軌跡看不出來，不用暫停記錄。
    let overlapsDrawing: Bool
    /// 逐段轉彎說明（語音導航用）
    var steps: [RouteStep] = []
}

struct RouteStep: Identifiable {
    let id = UUID()
    let instruction: String
    let distance: Double
    /// 這一步從這段路線起點算起的距離（公尺）：語音導航在快到這裡時提示
    var start = 0.0
    /// 念出來的說法（不念括號裡的方位，「m」念成「公尺」）
    var speech = ""
}

struct PlannedRoute: Identifiable {
    let id = UUID()
    let title: String
    let strokes: [RoutedStroke]
    /// transits[i] 連接 strokes[i] 與 strokes[i+1]
    let transits: [Transit]

    var drawingLength: Double { strokes.reduce(0) { $0 + $1.length } }
    var transitLength: Double { transits.reduce(0) { $0 + $1.length } }
    var pausableTransitLength: Double { transits.filter { !$0.overlapsDrawing }.reduce(0) { $0 + $1.length } }
    var worstMeanDeviation: Double { strokes.map(\.meanDeviation).max() ?? 0 }
    var worstMaxDeviation: Double { strokes.map(\.maxDeviation).max() ?? 0 }
    /// 越小越好
    var score: Double { worstMeanDeviation + 0.1 * worstMaxDeviation }
    var needsNoPause: Bool { transits.allSatisfy(\.overlapsDrawing) }

    /// 依跑步順序排好的所有路段。
    var legs: [Leg] {
        var out: [Leg] = []
        for (i, s) in strokes.enumerated() {
            out.append(Leg(kind: .draw(label: s.label, colorIndex: s.glyphIndex), coordinates: s.coordinates, steps: s.steps))
            if i < transits.count {
                out.append(Leg(kind: .transit(pausable: !transits[i].overlapsDrawing), coordinates: transits[i].coordinates,
                               steps: transits[i].steps))
            }
        }
        return out
    }

    struct Leg {
        enum Kind: Equatable {
            case draw(label: String, colorIndex: Int)
            case transit(pausable: Bool)
        }
        let kind: Kind
        let coordinates: [CLLocationCoordinate2D]
        var steps: [RouteStep] = []
    }
}
