import Foundation
import MapKit
import Observation
import SwiftUI

@MainActor
@Observable
final class PlannerViewModel {
    enum Mode: String, CaseIterable, Identifiable {
        case text, draw
        var id: String { rawValue }
        var label: String { self == .text ? "文字" : "手繪圖形" }
    }

    enum Phase: Equatable {
        case idle
        case loadingRoads
        case planning(Double)
        case failed(String)
    }

    var mode: Mode = .text
    var text = "307"
    var size: ShapeSize = .medium
    var allowRotation = true
    var satellite = false

    var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    var visibleRegion: MKCoordinateRegion?

    var phase: Phase = .idle
    var candidates: [PlannedRoute] = []
    var selectedIndex = 0
    var selected: PlannedRoute? { candidates.indices.contains(selectedIndex) ? candidates[selectedIndex] : nil }

    // 手繪
    var isDrawing = false
    var drawnStrokes: [[CLLocationCoordinate2D]] = []
    var currentStroke: [CLLocationCoordinate2D] = []

    @ObservationIgnored private var graph: RoadGraph?
    @ObservationIgnored private var planner: ShapePlanner?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let client = OverpassClient()

    /// 一次規劃的區域上限（公尺），太大下載和計算都會很久
    static let maxRegionSize = 8_000.0

    var isBusy: Bool {
        switch phase {
        case .loadingRoads, .planning: return true
        default: return false
        }
    }

    // MARK: 文字

    func planText() {
        guard let region = visibleRegion else { phase = .failed("請先移動地圖到要跑的區域。"); return }
        let box = OverpassClient.BoundingBox(
            south: region.center.latitude - region.span.latitudeDelta / 2,
            west: region.center.longitude - region.span.longitudeDelta / 2,
            north: region.center.latitude + region.span.latitudeDelta / 2,
            east: region.center.longitude + region.span.longitudeDelta / 2)
        let halfW = region.span.longitudeDelta / 2 * 111_320 * cos(region.center.latitude * .pi / 180)
        let halfH = region.span.latitudeDelta / 2 * 110_540
        guard max(halfW, halfH) * 2 <= Self.maxRegionSize else {
            phase = .failed("區域太大了，請把地圖放大到約 \(Int(Self.maxRegionSize / 1000)) 公里範圍內。")
            return
        }
        let text = self.text
        var options = PlannerOptions()
        options.size = size
        options.allowRotation = allowRotation
        // 字的中心只在畫面中央 70% 的範圍內搜尋，避免字跑出畫面
        let half = XY(halfW * 0.7, halfH * 0.7)
        run(box: box) { planner, progress in
            try planner.planText(text, regionCenter: region.center, regionHalfSize: half, options: options, progress: progress)
        }
    }

    // MARK: 手繪

    func addDrawPoint(_ c: CLLocationCoordinate2D) {
        if let last = currentStroke.last {
            let d = CLLocation(latitude: last.latitude, longitude: last.longitude)
                .distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < 8 { return }
        }
        currentStroke.append(c)
    }

    func endStroke() {
        if currentStroke.count > 1 { drawnStrokes.append(currentStroke) }
        currentStroke = []
    }

    func undoStroke() { if !drawnStrokes.isEmpty { drawnStrokes.removeLast() } }

    func clearDrawing() { drawnStrokes = []; currentStroke = []; candidates = [] }

    func snapDrawing() {
        let strokes = drawnStrokes
        guard let box = OverpassClient.BoundingBox.around(strokes.flatMap { $0 })?.expanded(byMeters: 400) else {
            phase = .failed("請先在地圖上畫出圖形。")
            return
        }
        isDrawing = false
        run(box: box) { planner, _ in
            try [planner.snapFreehand(strokes)]
        }
    }

    // MARK: 共用

    func cancel() {
        task?.cancel()
        phase = .idle
    }

    private func run(box: OverpassClient.BoundingBox,
                     _ work: @escaping (ShapePlanner, @escaping (Double) -> Void) throws -> [PlannedRoute]) {
        task?.cancel()
        candidates = []
        selectedIndex = 0
        task = Task {
            do {
                let planner = try await loadPlanner(for: box)
                phase = .planning(0)
                // 計算量大，放到背景執行緒；取消時一併取消
                let inner = Task.detached(priority: .userInitiated) { [weak self] in
                    try work(planner) { p in
                        Task { @MainActor in
                            if case .planning? = self?.phase { self?.phase = .planning(p) }
                        }
                    }
                }
                let routes = try await withTaskCancellationHandler {
                    try await inner.value
                } onCancel: {
                    inner.cancel()
                }
                candidates = routes
                phase = .idle
                if let first = routes.first { focus(on: first) }
            } catch is CancellationError {
                phase = .idle
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func loadPlanner(for box: OverpassClient.BoundingBox) async throws -> ShapePlanner {
        if let g = graph, let p = planner,
           g.contains(CLLocationCoordinate2D(latitude: box.south, longitude: box.west)),
           g.contains(CLLocationCoordinate2D(latitude: box.north, longitude: box.east)) {
            return p
        }
        phase = .loadingRoads
        // 多抓一圈，讓字靠邊時也有路可貼
        let g = try await client.fetchRoads(in: box.expanded(byMeters: 500))
        guard g.nodeCount > 0 else { throw PlannerError.noRoads }
        let p = await Task.detached { ShapePlanner(graph: g) }.value
        graph = g
        planner = p
        return p
    }

    func focus(on route: PlannedRoute) {
        let all = route.strokes.flatMap(\.coordinates) + route.transits.flatMap(\.coordinates)
        guard let b = OverpassClient.BoundingBox.around(all)?.expanded(byMeters: 250) else { return }
        camera = .region(MKCoordinateRegion(
            center: b.center,
            span: MKCoordinateSpan(latitudeDelta: b.north - b.south, longitudeDelta: b.east - b.west)))
    }
}

enum RoutePalette {
    static let colors: [Color] = [.red, .blue, .green, .orange, .purple, .pink, .teal, .indigo, .brown, .mint]
    static func color(_ i: Int) -> Color { colors[i % colors.count] }
}
