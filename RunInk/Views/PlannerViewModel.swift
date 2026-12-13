import Foundation
import MapKit
import Observation
import SwiftUI
import simd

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
    /// 地圖畫面上方朝向的方位（度，0 = 北、90 = 東）
    var mapHeading = 0.0
    /// 地圖「看得到的部分」在螢幕上的位置（點，整個螢幕的座標）：已經扣掉標題列和下方面板
    var mapFrame = CGRect.zero
    /// 候選方案面板的高度（點）。規劃完才會出現，所以規劃前就要先把它的位置留出來。
    var candidatePanelHeight: CGFloat = 170
    /// 把螢幕上的一點（整個螢幕的座標，和 mapFrame 一樣）換成經緯度，由畫面提供（MapProxy）
    @ObservationIgnored var coordinateAt: ((CGPoint) -> CLLocationCoordinate2D?)?
    /// 候選方案面板和下面控制面板之間的間距（點）
    static let candidatePanelGap: CGFloat = 10

    func mapCameraChanged(_ context: MapCameraUpdateContext) {
        mapHeading = context.camera.heading
        // 畫圖時用兩根手指把地圖移到別處：那裡的道路資料也要先下載，才能即時貼合
        if isDrawing { ensureRoadsForDrawing() }
    }

    var phase: Phase = .idle
    var candidates: [PlannedRoute] = []
    /// 換方案時重新播放一次跑步順序
    var selectedIndex = 0 { didSet { if selectedIndex != oldValue { playRoute() } } }

    // 依跑步順序播放路線
    /// 正在播放的路線；nil 表示沒有在播放，整條路線直接顯示
    private(set) var playback: RouteProgress?
    /// 目前播放到的距離（公尺，從路線起點算）
    private(set) var playbackDistance = 0.0
    @ObservationIgnored private var playbackTask: Task<Void, Never>?
    var selected: PlannedRoute? { candidates.indices.contains(selectedIndex) ? candidates[selectedIndex] : nil }

    // 手繪
    /// 手畫的一筆，和它貼到道路上的樣子（還沒算好、或附近沒有路時是 nil）
    struct DrawnStroke: Identifiable {
        let id = UUID()
        var raw: [CLLocationCoordinate2D]
        var snapped: [CLLocationCoordinate2D]?
    }

    var isDrawing = false
    var drawnStrokes: [DrawnStroke] = []
    var currentStroke: [CLLocationCoordinate2D] = []
    /// 正在畫的這一筆即時貼合道路的結果
    var currentSnapped: [CLLocationCoordinate2D] = []
    /// 道路資料準備好了，畫的線可以即時貼合
    var canSnapLive: Bool { planner != nil }

    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewPending = false
    /// 每開始新的一筆加 1；上一筆還沒算完的預覽就不再套用
    @ObservationIgnored private var strokeGeneration = 0
    /// 畫圖時正在下載的道路範圍：移動地圖後如果還在這個範圍內，就不必重新下載
    @ObservationIgnored private var loadingDrawBox: OverpassClient.BoundingBox?

    @ObservationIgnored private var graph: RoadGraph?
    private var planner: ShapePlanner?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// 每次規劃（或取消）加 1；舊任務看到編號不同就不再更新畫面
    @ObservationIgnored private var runID = 0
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
        guard let area = selectedArea() else { phase = .failed("請先移動地圖到要跑的區域。"); return }
        guard max(area.halfSize.x, area.halfSize.y) * 2 <= Self.maxRegionSize else {
            phase = .failed("區域太大了，請把地圖放大到約 \(Int(Self.maxRegionSize / 1000)) 公里範圍內。")
            return
        }
        let text = self.text
        var options = PlannerOptions()
        options.size = size
        options.allowRotation = allowRotation
        // 字的上方朝畫面上方：地圖轉了幾度，字就跟著轉
        options.heading = mapHeading
        run(box: area.box) { planner, progress in
            try planner.planText(text, regionCenter: area.center, regionHalfSize: area.halfSize,
                                 options: options, progress: progress)
        }
    }

    /// 使用者選定的畫面中「看得到」的部分：扣掉候選方案面板和一點邊距。
    /// 直接問地圖四個角落的經緯度，地圖旋轉、面板高度都不用自己換算。
    /// 回傳中心、半寬與半高（公尺，沿著畫面方向），以及要下載道路資料的範圍。
    private func selectedArea() -> (center: CLLocationCoordinate2D, halfSize: XY, box: OverpassClient.BoundingBox)? {
        guard let coordinateAt, mapFrame.width > 0, mapFrame.height > 0 else { return nil }
        let margin: CGFloat = 16
        // 候選方案面板浮在地圖下緣（規劃完才出現）：一律留出它的位置
        let reserved = candidatePanelHeight + Self.candidatePanelGap
        let left = mapFrame.minX + margin, right = mapFrame.maxX - margin
        let top = mapFrame.minY + margin, bottom = mapFrame.maxY - margin - reserved
        guard right > left, bottom > top,
              let tl = coordinateAt(CGPoint(x: left, y: top)), let tr = coordinateAt(CGPoint(x: right, y: top)),
              let bl = coordinateAt(CGPoint(x: left, y: bottom)), let br = coordinateAt(CGPoint(x: right, y: bottom)),
              let box = OverpassClient.BoundingBox.around([tl, tr, bl, br])
        else { return nil }
        let proj = LocalProjection(center: box.center)
        let (ptl, ptr, pbl, pbr) = (proj.xy(tl), proj.xy(tr), proj.xy(bl), proj.xy(br))
        let center = proj.coordinate((ptl + ptr + pbl + pbr) / 4)
        let halfSize = XY(simd_distance(ptl, ptr), simd_distance(ptl, pbl)) / 2
        return (center, halfSize, box)
    }

    // MARK: 手繪

    func startDrawing() {
        stopPlayback()
        candidates = []
        selectedIndex = 0
        isDrawing = true
        ensureRoadsForDrawing()
    }

    /// 完成繪圖：直接把所有筆畫接成可以跑的路線
    func finishDrawing() {
        endStroke()
        isDrawing = false
        if drawnStrokes.isEmpty { return }
        snapDrawing()
    }

    func addDrawPoint(_ c: CLLocationCoordinate2D) {
        if let last = currentStroke.last {
            let d = CLLocation(latitude: last.latitude, longitude: last.longitude)
                .distance(from: CLLocation(latitude: c.latitude, longitude: c.longitude))
            if d < 8 { return }
        }
        currentStroke.append(c)
        schedulePreview()
    }

    func endStroke() {
        defer {
            currentStroke = []
            currentSnapped = []
            strokeGeneration += 1
        }
        guard currentStroke.count > 1 else { return }
        // 先用最後一次預覽頂著，背景再把整筆重算一次
        let s = DrawnStroke(raw: currentStroke, snapped: currentSnapped.count > 1 ? currentSnapped : nil)
        drawnStrokes.append(s)
        snap(strokeID: s.id)
    }

    /// 這一筆不算（例如其實是想用兩根手指移動地圖）
    func cancelStroke() {
        currentStroke = []
        currentSnapped = []
        strokeGeneration += 1
    }

    func undoStroke() { if !drawnStrokes.isEmpty { drawnStrokes.removeLast() } }

    func clearDrawing() {
        stopPlayback()
        drawnStrokes = []
        cancelStroke()
        candidates = []
    }

    /// 邊畫邊貼合：一次只算一個，算的時候又有新的點，就等算完再用最新的筆畫重算
    private func schedulePreview() {
        guard let planner, currentStroke.count > 1 else { return }
        if previewTask != nil { previewPending = true; return }
        let stroke = currentStroke
        let gen = strokeGeneration
        previewTask = Task {
            let snapped = await Task.detached(priority: .userInitiated) { planner.snapStroke(stroke) }.value
            previewTask = nil
            if gen == strokeGeneration, let snapped { currentSnapped = snapped }
            if previewPending {
                previewPending = false
                schedulePreview()
            }
        }
    }

    /// 把已經畫好的一筆重新貼合（剛畫完，或換了道路資料）
    private func snap(strokeID: UUID) {
        guard let planner, let s = drawnStrokes.first(where: { $0.id == strokeID }) else { return }
        let raw = s.raw
        Task {
            let snapped = await Task.detached(priority: .userInitiated) { planner.snapStroke(raw) }.value
            // 這段時間內這一筆可能被復原或清掉了，或道路資料又換了
            guard self.planner === planner, let i = drawnStrokes.firstIndex(where: { $0.id == strokeID }) else { return }
            drawnStrokes[i].snapped = snapped
        }
    }

    /// 開始畫或移動地圖後：確定畫面上和已畫筆畫的範圍都有道路資料，沒有就下載
    private func ensureRoadsForDrawing() {
        var coords = drawnStrokes.flatMap(\.raw)
        if let coordinateAt, mapFrame.width > 0, mapFrame.height > 0 {
            let corners = [CGPoint(x: mapFrame.minX, y: mapFrame.minY), CGPoint(x: mapFrame.maxX, y: mapFrame.minY),
                           CGPoint(x: mapFrame.minX, y: mapFrame.maxY), CGPoint(x: mapFrame.maxX, y: mapFrame.maxY)]
            coords += corners.compactMap(coordinateAt)
        }
        guard let box = OverpassClient.BoundingBox.around(coords) else { return }
        if let graph, graph.contains(CLLocationCoordinate2D(latitude: box.south, longitude: box.west)),
           graph.contains(CLLocationCoordinate2D(latitude: box.north, longitude: box.east)) {
            return
        }
        if phase == .loadingRoads, let l = loadingDrawBox?.expanded(byMeters: 500),
           l.south <= box.south, l.west <= box.west, l.north >= box.north, l.east >= box.east {
            return
        }
        let proj = LocalProjection(center: box.center)
        let size = proj.xy(CLLocationCoordinate2D(latitude: box.north, longitude: box.east))
            - proj.xy(CLLocationCoordinate2D(latitude: box.south, longitude: box.west))
        guard max(size.x, size.y) <= Self.maxRegionSize else {
            phase = .failed("範圍太大，畫的線沒辦法即時貼合道路。請把地圖放大到約 \(Int(Self.maxRegionSize / 1000)) 公里範圍內。")
            return
        }
        task?.cancel()
        runID += 1
        let id = runID
        loadingDrawBox = box
        task = Task {
            do {
                _ = try await loadPlanner(for: box, runID: id)
                guard id == runID else { return }
                phase = .idle
                // 換了道路資料：已畫的筆畫和正在畫的這一筆都重新貼合
                for s in drawnStrokes { snap(strokeID: s.id) }
                schedulePreview()
            } catch {
                guard id == runID, !Task.isCancelled, !(error is CancellationError) else { return }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// 在地圖上依跑步順序把路線跑一遍：先畫第 1 筆，接著移動段，再第 2 筆……
    func playRoute() {
        stopPlayback()
        guard let r = selected else { return }
        let progress = RouteProgress(route: r)
        guard progress.total > 0 else { return }
        // 短的路線放慢一點、長的路線不要等太久：4～12 秒播完
        let duration = min(12, max(4, progress.total / 500))
        playback = progress
        playbackDistance = 0
        playbackTask = Task {
            let start = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                let t = (ContinuousClock.now - start) / .seconds(duration)
                if t >= 1 { break }
                playbackDistance = progress.total * t
            }
            guard !Task.isCancelled else { return }
            stopPlayback()
        }
    }

    func stopPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        playback = nil
    }

    /// 清除規劃好的路線（手繪的線條保留），可以調整地圖再重新規劃。
    func clearRoutes() {
        stopPlayback()
        cancel()
        candidates = []
        selectedIndex = 0
    }

    func snapDrawing() {
        let strokes = drawnStrokes.map(\.raw)
        guard let box = OverpassClient.BoundingBox.around(strokes.flatMap { $0 })?.expanded(byMeters: 400) else {
            phase = .failed("請先在地圖上畫出圖形。")
            return
        }
        isDrawing = false
        // 貼合成功後清掉手畫的線，只留下要跑的路線；失敗時保留，方便重試
        run(box: box, onSuccess: { [weak self] in
            self?.drawnStrokes = []
            self?.cancelStroke()
        }) { planner, _ in
            try [planner.snapFreehand(strokes)]
        }
    }

    // MARK: 共用

    func cancel() {
        task?.cancel()
        runID += 1   // 讓還沒結束的舊任務不能再改畫面狀態
        phase = .idle
    }

    private func run(box: OverpassClient.BoundingBox,
                     onSuccess: (() -> Void)? = nil,
                     _ work: @escaping (ShapePlanner, @escaping (Double) -> Void) throws -> [PlannedRoute]) {
        task?.cancel()
        runID += 1
        let id = runID
        stopPlayback()
        candidates = []
        selectedIndex = 0
        // 進度回報：只更新「目前這一次」規劃的進度
        let report: (Double) -> Void = { [weak self] p in
            Task { @MainActor in self?.reportProgress(p, runID: id) }
        }
        task = Task {
            do {
                let planner = try await loadPlanner(for: box, runID: id)
                guard id == runID else { return }
                phase = .planning(0)
                // 計算量大，放到背景執行緒；取消時一併取消
                let inner = Task.detached(priority: .userInitiated) {
                    try work(planner, report)
                }
                let routes = try await withTaskCancellationHandler {
                    try await inner.value
                } onCancel: {
                    inner.cancel()
                }
                guard id == runID else { return }
                // 地圖維持使用者選定的畫面，不自動移動或旋轉
                candidates = routes
                phase = .idle
                onSuccess?()
                playRoute()
            } catch {
                // 被取消或已被新的規劃取代：不顯示錯誤（下載中取消會丟 URLError.cancelled）
                guard id == runID, !Task.isCancelled, !(error is CancellationError) else { return }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    private func reportProgress(_ p: Double, runID id: Int) {
        guard id == runID, case .planning = phase else { return }
        phase = .planning(p)
    }

    private func loadPlanner(for box: OverpassClient.BoundingBox, runID id: Int) async throws -> ShapePlanner {
        if let g = graph, let p = planner,
           g.contains(CLLocationCoordinate2D(latitude: box.south, longitude: box.west)),
           g.contains(CLLocationCoordinate2D(latitude: box.north, longitude: box.east)) {
            return p
        }
        if id == runID { phase = .loadingRoads }
        // 多抓一圈，讓字靠邊時也有路可貼
        let g = try await client.fetchRoads(in: box.expanded(byMeters: 500))
        guard g.nodeCount > 0 else { throw PlannerError.noRoads }
        let p = await Task.detached { ShapePlanner(graph: g) }.value
        try Task.checkCancellation()
        graph = g
        planner = p
        return p
    }
}

enum RoutePalette {
    static let colors: [Color] = [.red, .blue, .green, .orange, .purple, .pink, .teal, .indigo, .brown, .mint]
    static func color(_ i: Int) -> Color { colors[i % colors.count] }
}
