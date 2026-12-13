import SwiftUI

struct RouteDetailView: View {
    let route: PlannedRoute
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    RouteSummary(route: route)
                    if let up = route.rotationDegrees, min(up, 360 - up) >= 5 {
                        Text("字的上方朝向\(compassName(up))（方位 \(Int(up.rounded()) % 360)°）。看跑完的軌跡時，把地圖轉到上方朝\(compassName(up))就能正著看。")
                            .font(.caption)
                    }
                    Text("出發前請用衛星地圖或實地確認：遇到柵欄、「私人土地」告示就不要進入。地圖資料不一定標記了所有私人道路。")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                ForEach(Array(route.strokes.enumerated()), id: \.element.id) { i, s in
                    Section {
                        if let c = s.coordinates.first {
                            Text(String(format: "起點座標：%.6f, %.6f", c.latitude, c.longitude))
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                        ForEach(Array(s.steps.enumerated()), id: \.element.id) { n, step in
                            Text("\(n + 1). \(step.instruction)")
                        }
                        if i < route.transits.count {
                            let t = route.transits[i]
                            Label(t.overlapsDrawing
                                  ? "移動 \(Int(t.length)) m 到下一段起點（沿已畫的線，不用暫停）"
                                  : "移動 \(Int(t.length)) m 到下一段起點（建議暫停記錄）",
                                  systemImage: t.overlapsDrawing ? "arrow.turn.down.right" : "pause.circle")
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        HStack {
                            Circle().fill(RoutePalette.color(s.glyphIndex)).frame(width: 10, height: 10)
                            Text("\(s.label)（\(km(s.length))）")
                        }
                    }
                }
            }
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

/// 方位角（度）→「東北方」這類說法
private func compassName(_ degrees: Double) -> String {
    let names = ["北方", "東北方", "東方", "東南方", "南方", "西南方", "西方", "西北方"]
    let d = ShapePlanner.normalizedDegrees(degrees)
    return names[Int(((d + 22.5) / 45).rounded(.down)) % 8]
}
