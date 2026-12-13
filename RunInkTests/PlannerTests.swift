import XCTest
import CoreLocation
@testable import RunInk

/// 用人工棋盤路網測試規劃核心（不需要網路）。在 Xcode 按 ⌘U 執行。
final class PlannerTests: XCTestCase {
    private let center = CLLocationCoordinate2D(latitude: 23.86, longitude: 121.50)

    private func makeGrid(spacing: Double = 100, n: Int = 41, rotationDeg: Double = 0) -> RoadGraph {
        let proj = LocalProjection(center: center)
        var nodes: [Int64: CLLocationCoordinate2D] = [:]
        func id(_ i: Int, _ j: Int) -> Int64 { Int64(i * 1000 + j) }
        let half = Double(n - 1) / 2 * spacing
        for i in 0..<n {
            for j in 0..<n {
                let p = Geometry.rotate(XY(Double(i) * spacing - half, Double(j) * spacing - half),
                                        by: rotationDeg * .pi / 180)
                nodes[id(i, j)] = proj.coordinate(p)
            }
        }
        var ways: [RawWay] = []
        for i in 0..<n { ways.append(RawWay(nodeIDs: (0..<n).map { id(i, $0) }, penalty: 1, name: "直\(i)路")) }
        for j in 0..<n { ways.append(RawWay(nodeIDs: (0..<n).map { id($0, j) }, penalty: 1, name: "橫\(j)街")) }
        return RoadGraph(projection: proj, nodes: nodes, ways: ways, bounds: (23.8, 121.4, 23.9, 121.6))
    }

    func testPlan307OnGrid() throws {
        let planner = ShapePlanner(graph: makeGrid())
        var options = PlannerOptions()
        options.size = .medium
        let routes = try planner.planText("307", regionCenter: center, regionHalfSize: XY(700, 700),
                                          options: options) { _ in }
        XCTAssertFalse(routes.isEmpty)
        let best = try XCTUnwrap(routes.first)
        XCTAssertEqual(best.strokes.map(\.label), ["3", "0", "7"])
        XCTAssertEqual(best.transits.count, 2)
        XCTAssertLessThan(best.worstMeanDeviation, 30, "字形應該貼得很好")
        XCTAssertGreaterThan(best.drawingLength, 2_000)
        XCTAssertFalse(best.strokes[0].steps.isEmpty)
    }

    func testRotatedGridIsFollowed() throws {
        // 道路斜 33 度（像花東縱谷），允許旋轉時應該找得到貼合的角度
        let planner = ShapePlanner(graph: makeGrid(rotationDeg: 33))
        var options = PlannerOptions()
        options.allowRotation = true
        let routes = try planner.planText("70", regionCenter: center, regionHalfSize: XY(600, 600),
                                          options: options) { _ in }
        let best = try XCTUnwrap(routes.first)
        XCTAssertLessThan(best.worstMeanDeviation, 35)
    }

    func testTextFollowsMapHeading() throws {
        // 地圖轉到上方朝東（heading 90°）：字的上方朝東，所以從左到右讀 = 從北往南排
        let planner = ShapePlanner(graph: makeGrid())
        var options = PlannerOptions()
        options.heading = 90
        options.allowRotation = false
        let routes = try planner.planText("307", regionCenter: center, regionHalfSize: XY(700, 700),
                                          options: options) { _ in }
        let best = try XCTUnwrap(routes.first)
        XCTAssertEqual(try XCTUnwrap(best.rotationDegrees), 90, accuracy: 3)
        XCTAssertLessThan(best.worstMeanDeviation, 30)
        let proj = LocalProjection(center: center)
        func centroidY(_ s: RoutedStroke) -> Double { s.coordinates.map { proj.xy($0).y }.reduce(0, +) / Double(s.coordinates.count) }
        XCTAssertGreaterThan(centroidY(best.strokes[0]), centroidY(best.strokes[2]) + 300, "「3」應該在「7」的北邊")
    }

    func testRotationSearchIsCenteredOnMapHeading() throws {
        // 道路斜 33°（逆時針）：字的上方朝方位 57° 時剛好對齊。
        // 地圖轉到 50°，在 5°–95° 之間搜尋，應該找到 57° 左右
        let planner = ShapePlanner(graph: makeGrid(rotationDeg: 33))
        var options = PlannerOptions()
        options.heading = 50
        let routes = try planner.planText("70", regionCenter: center, regionHalfSize: XY(600, 600),
                                          options: options) { _ in }
        let best = try XCTUnwrap(routes.first)
        XCTAssertEqual(try XCTUnwrap(best.rotationDegrees), 57, accuracy: 4)
        XCTAssertLessThan(best.worstMeanDeviation, 35)
    }

    func testTextStaysInsideSelectedView() throws {
        // 選定的畫面：中心偏東北、寬 1600 m × 高 1000 m、上方朝方位 30°
        let planner = ShapePlanner(graph: makeGrid())
        let proj = LocalProjection(center: center)
        let viewCenter = proj.coordinate(XY(250, 150))
        var options = PlannerOptions()
        options.heading = 30
        options.size = .small
        let half = XY(800, 500)
        let routes = try planner.planText("307", regionCenter: viewCenter, regionHalfSize: half,
                                          options: options) { _ in }
        XCTAssertFalse(routes.isEmpty)
        let c = proj.xy(viewCenter)
        for route in routes {
            for stroke in route.strokes {
                for coord in stroke.coordinates {
                    // 轉到畫面座標；路線貼著道路走，容許超出字形範圍一點點
                    let q = Geometry.rotate(proj.xy(coord) - c, by: 30 * .pi / 180)
                    XCTAssertLessThan(abs(q.x), half.x + 60, "\(stroke.label) 跑出畫面左右")
                    XCTAssertLessThan(abs(q.y), half.y + 60, "\(stroke.label) 跑出畫面上下")
                }
            }
        }
    }

    func testViewTooSmallForReadableLetters() {
        // 400 m 寬的畫面：「307」最多只有 160 m 高，太小，跑不出字形
        let planner = ShapePlanner(graph: makeGrid())
        XCTAssertThrowsError(try planner.planText("307", regionCenter: center, regionHalfSize: XY(200, 200),
                                                  options: PlannerOptions()) { _ in }) { error in
            XCTAssertEqual(error as? PlannerError, .viewTooSmall)
        }
    }

    func testLettersFillTheSelectedView() throws {
        // 畫面 2000 m 寬：「307」（寬是高的 2.5 倍）最大 800 m 高；選「大」應該接近填滿
        let planner = ShapePlanner(graph: makeGrid())
        var options = PlannerOptions()
        options.size = .large
        let routes = try planner.planText("307", regionCenter: center, regionHalfSize: XY(1_000, 1_000),
                                          options: options) { _ in }
        let height = try XCTUnwrap(routes.first?.letterHeight)
        XCTAssertGreaterThan(height, 600)
        XCTAssertLessThanOrEqual(height, 810)
    }

    func testFreehandSquareSnapsToRoads() throws {
        let planner = ShapePlanner(graph: makeGrid())
        let proj = LocalProjection(center: center)
        // 手繪一個稍微歪掉的正方形（偏離道路 20 公尺）
        let square = [XY(-280, -320), XY(320, -280), XY(280, 320), XY(-320, 280), XY(-280, -320)]
        let route = try planner.snapFreehand([square.map { proj.coordinate($0) }])
        XCTAssertEqual(route.strokes.count, 1)
        XCTAssertLessThan(route.worstMeanDeviation, 35)
        XCTAssertEqual(route.strokes[0].length, 2_400, accuracy: 300)
    }

    func testLiveSnapFollowsRoadsQuickly() throws {
        // 邊畫邊貼合：一筆歪歪的 L 形要貼到道路上，而且要夠快
        let planner = ShapePlanner(graph: makeGrid())
        let proj = LocalProjection(center: center)
        var raw: [XY] = []
        for k in 0...40 { raw.append(XY(15 + Double(k % 3) * 4, Double(k) * 15)) }      // 往北 600 m
        for k in 1...40 { raw.append(XY(15 + Double(k) * 15, 600 - Double(k % 3) * 4)) } // 往東 600 m
        let start = Date()
        let snapped = try XCTUnwrap(planner.snapStroke(raw.map { proj.coordinate($0) }))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
        // 每個貼好的點都在棋盤道路上（x 或 y 是 100 的倍數）
        for c in snapped {
            let p = proj.xy(c)
            let onRoad = min(abs(p.x - (p.x / 100).rounded() * 100), abs(p.y - (p.y / 100).rounded() * 100)) < 1
            XCTAssertTrue(onRoad, "\(p)")
        }
        XCTAssertEqual(proj.xy(snapped.first!).y, 0, accuracy: 1)
        XCTAssertEqual(proj.xy(snapped.last!).x, 600, accuracy: 1)
        // 離道路很遠的地方沒得貼
        XCTAssertNil(planner.snapStroke([XY(50_000, 50_000), XY(50_500, 50_000)].map { proj.coordinate($0) }))
    }

    func testPlaybackFollowsRunningOrder() throws {
        // 兩筆：先往北 400 m，移動段回到起點附近，再往東 300 m
        let planner = ShapePlanner(graph: makeGrid())
        let proj = LocalProjection(center: center)
        let a = [XY(0, 0), XY(0, 400)].map { proj.coordinate($0) }
        let b = [XY(0, 0), XY(300, 0)].map { proj.coordinate($0) }
        let route = try planner.snapFreehand([a, b])
        let progress = RouteProgress(route: route)
        XCTAssertEqual(progress.total, route.drawingLength + route.transitLength, accuracy: 5)

        // 一開始在第 1 筆的起點，什麼都還沒跑
        XCTAssertTrue(progress.revealed(at: 0).isEmpty)
        let p0 = try XCTUnwrap(progress.position(at: 0))
        XCTAssertEqual(proj.xy(p0.coordinate).y, 0, accuracy: 1)
        XCTAssertEqual(p0.kind, .draw(label: "第 1 筆", colorIndex: 0))

        // 跑了 200 m：還在第 1 筆中間
        let mid = progress.revealed(at: 200)
        XCTAssertEqual(mid.count, 1)
        XCTAssertEqual(proj.xy(mid[0].coordinates.last!).y, 200, accuracy: 1)

        // 跑完全部：每一段都出現，順序是 第 1 筆 → 移動段 → 第 2 筆，最後停在第 2 筆終點
        let all = progress.revealed(at: progress.total)
        XCTAssertEqual(all.map(\.id), Array(route.legs.indices))
        guard case .draw(label: "第 2 筆", _) = all.last!.kind else { return XCTFail("\(all.last!.kind)") }
        let end = try XCTUnwrap(progress.position(at: progress.total + 100))
        XCTAssertEqual(proj.xy(end.coordinate).x, 300, accuracy: 1)
    }

    func testOverlappingTransitNeedsNoPause() throws {
        // 「3」右邊那一豎和「0」的左邊共用道路時，移動段應該被標成不用暫停
        let planner = ShapePlanner(graph: makeGrid())
        let proj = LocalProjection(center: center)
        let a = [XY(0, 0), XY(0, 400)].map { proj.coordinate($0) }
        let b = [XY(0, 0), XY(300, 0)].map { proj.coordinate($0) }
        let route = try planner.snapFreehand([a, b])
        XCTAssertEqual(route.transits.count, 1)
        XCTAssertTrue(route.transits[0].overlapsDrawing)
    }

    func testUnsupportedCharacterThrows() {
        let planner = ShapePlanner(graph: makeGrid(n: 5))
        XCTAssertThrowsError(try planner.planText("中", regionCenter: center, regionHalfSize: XY(100, 100),
                                                  options: PlannerOptions()) { _ in })
    }

    func testRoadFilterExcludesPrivateRoads() {
        XCTAssertNil(RoadFilter.penalty(for: ["highway": "service", "access": "private"]))
        XCTAssertNil(RoadFilter.penalty(for: ["highway": "residential", "access": "no"]))
        XCTAssertNil(RoadFilter.penalty(for: ["highway": "footway", "foot": "no"]))
        XCTAssertNil(RoadFilter.penalty(for: ["highway": "service", "service": "driveway"]))
        XCTAssertNil(RoadFilter.penalty(for: ["highway": "motorway"]))
        XCTAssertNotNil(RoadFilter.penalty(for: ["highway": "track", "access": "private", "foot": "yes"]))
        XCTAssertNotNil(RoadFilter.penalty(for: ["highway": "residential", "oneway": "yes"]), "單行道可以跑")
        XCTAssertEqual(RoadFilter.penalty(for: ["highway": "trunk"]), 3.0)
        XCTAssertNil(RoadFilter.penalty(for: ["highway": "trunk", "motorroad": "yes"]), "快速公路不能跑")
        XCTAssertNil(RoadFilter.penalty(for: ["highway": "primary", "foot": "use_sidepath"]))
    }

    func testFontCoverage() {
        for ch in "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" {
            let g = StrokeFont.glyph(for: ch)
            XCTAssertNotNil(g, "缺少字形 \(ch)")
            guard let g else { continue }
            XCTAssertFalse(g.strokes.isEmpty)
            for p in g.strokes.flatMap({ $0 }) {
                XCTAssert(p.x >= -0.01 && p.x <= g.width + 0.01 && p.y >= -0.01 && p.y <= 1.01, "\(ch) 超出字框")
            }
        }
        XCTAssertNotNil(StrokeFont.glyph(for: "a"), "小寫應自動轉大寫")
    }

    func testGPXExport() throws {
        let planner = ShapePlanner(graph: makeGrid())
        let proj = LocalProjection(center: center)
        let route = try planner.snapFreehand([[XY(0, 0), XY(0, 300), XY(300, 300)].map { proj.coordinate($0) }])
        let gpx = GPXExporter.gpx(for: route)
        XCTAssertTrue(gpx.hasPrefix("<?xml"))
        XCTAssertTrue(gpx.contains("<trkpt"))
        XCTAssertTrue(gpx.hasSuffix("</gpx>\n"))
    }
}
