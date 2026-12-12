import SwiftUI

struct RouteDetailView: View {
    let route: PlannedRoute
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    RouteSummary(route: route)
                    if let rot = route.rotationDegrees, abs(rot) >= 5 {
                        Text("整組字旋轉約 \(Int(abs(rot).rounded()))°，跑完後把地圖轉個角度就能正著看。")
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
