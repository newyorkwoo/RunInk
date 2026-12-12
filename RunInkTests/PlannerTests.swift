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
