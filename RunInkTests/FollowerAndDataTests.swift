import XCTest
import CoreLocation
import simd
@testable import RunInk

/// 路線跟隨、逐段說明、Overpass 資料解析的測試（不需要網路）。
final class FollowerAndDataTests: XCTestCase {
    private let center = CLLocationCoordinate2D(latitude: 23.86, longitude: 121.50)
    private lazy var proj = LocalProjection(center: center)

    private func loc(_ x: Double, _ y: Double) -> CLLocation {
        let c = proj.coordinate(XY(x, y))
        return CLLocation(latitude: c.latitude, longitude: c.longitude)
    }

    private func coords(_ pts: [(Double, Double)]) -> [CLLocationCoordinate2D] {
        pts.map { proj.coordinate(XY($0.0, $0.1)) }
    }

    private func stroke(_ label: String, _ pts: [(Double, Double)]) -> RoutedStroke {
        RoutedStroke(label: label, glyphIndex: 0, coordinates: coords(pts), length: 0,
                     meanDeviation: 0, maxDeviation: 0, steps: [])
    }

    // MARK: - RouteFollower

    /// 第一筆往北（x = 0），移動到 25 m 外，第二筆往南（x = 25）：兩筆平行而且很近。
    private func parallelRoute() -> PlannedRoute {
        PlannedRoute(title: "平行",
                     strokes: [stroke("A", [(0, -200), (0, 200)]), stroke("B", [(25, 200), (25, -200)])],
                     transits: [Transit(coordinates: coords([(0, 200), (25, 200)]), length: 25, overlapsDrawing: false)])
    }

    func testFollowerAdvancesAlongRoute() throws {
        var f = RouteFollower(route: parallelRoute())
        var s = try XCTUnwrap(f.update(with: loc(0, -200)))
        XCTAssertEqual(s.legIndex, 0)
        s = try XCTUnwrap(f.update(with: loc(0, -100)))
        XCTAssertEqual(s.legIndex, 0)
        XCTAssertEqual(s.remainingInLeg, 300, accuracy: 10)
        _ = f.update(with: loc(0, 200))
        _ = f.update(with: loc(25, 200))
        s = try XCTUnwrap(f.update(with: loc(25, 100)))
        XCTAssertEqual(s.legIndex, 2, "應該在第二筆")
        XCTAssertEqual(s.remainingInLeg, 300, accuracy: 10)
    }

    func testFollowerDoesNotJumpToNearbyLaterLeg() throws {
        var f = RouteFollower(route: parallelRoute())
        _ = f.update(with: loc(0, -200))
        _ = f.update(with: loc(0, -50))
        // GPS 往東飄 14 m：離第二筆（11 m）比離第一筆（14 m）還近，但不應該跳過去
        let s = try XCTUnwrap(f.update(with: loc(14, 0)))
        XCTAssertEqual(s.legIndex, 0)
        XCTAssertEqual(s.remainingInLeg, 200, accuracy: 15)
    }

    func testFollowerHandlesLongStraightSegments() throws {
        // 道路資料只有兩端點、中間 1 km 沒有點
        let route = PlannedRoute(title: "長直路", strokes: [stroke("I", [(0, 0), (0, 1_000)])], transits: [])
        var f = RouteFollower(route: route)
        _ = f.update(with: loc(0, 0))
        let s = try XCTUnwrap(f.update(with: loc(3, 500)))
        XCTAssertLessThan(s.offRoute, 10, "跑在路線中間不應該被判為偏離")
        XCTAssertEqual(s.remainingInLeg, 500, accuracy: 15)
    }

    func testFollowerReportsOffRouteWithoutLosingProgress() throws {
        var f = RouteFollower(route: parallelRoute())
        _ = f.update(with: loc(0, -200))
        _ = f.update(with: loc(0, -100))
        let s = try XCTUnwrap(f.update(with: loc(-120, -100)))
        XCTAssertEqual(s.offRoute, 120, accuracy: 10)
        XCTAssertEqual(s.legIndex, 0)
        XCTAssertEqual(s.remainingInLeg, 300, accuracy: 10, "偏離時進度不變")
    }

    // MARK: - Directions

    private func makeGrid(n: Int = 41, spacing: Double = 100) -> RoadGraph {
        var nodes: [Int64: CLLocationCoordinate2D] = [:]
        func id(_ i: Int, _ j: Int) -> Int64 { Int64(i * 1000 + j) }
        let half = Double(n - 1) / 2 * spacing
        for i in 0..<n {
            for j in 0..<n { nodes[id(i, j)] = proj.coordinate(XY(Double(i) * spacing - half, Double(j) * spacing - half)) }
        }
        var ways: [RawWay] = []
        for i in 0..<n { ways.append(RawWay(nodeIDs: (0..<n).map { id(i, $0) }, penalty: 1, name: "直\(i)路")) }
        for j in 0..<n { ways.append(RawWay(nodeIDs: (0..<n).map { id($0, j) }, penalty: 1, name: "橫\(j)街")) }
        return RoadGraph(projection: proj, nodes: nodes, ways: ways, bounds: (23.8, 121.4, 23.9, 121.6))
    }

    private func path(_ g: RoadGraph, _ pts: [(Double, Double)]) -> [Int] {
        pts.map { p in g.points.firstIndex { simd_distance($0, XY(p.0, p.1)) < 1 }! }
    }

    func testDirectionsRightTurn() {
        let g = makeGrid()
        let steps = Directions.steps(for: path(g, [(0, 0), (0, 100), (0, 200), (0, 300), (100, 300), (200, 300)]), in: g)
        XCTAssertEqual(steps.count, 2)
        XCTAssertTrue(steps[0].instruction.hasPrefix("往北出發，沿直20路跑 300 m"), steps[0].instruction)
        XCTAssertTrue(steps[1].instruction.hasPrefix("右轉，沿橫23街跑 200 m（往東）"), steps[1].instruction)
    }

    func testDirectionsLeftTurnAndUTurn() {
        let g = makeGrid()
        let left = Directions.steps(for: path(g, [(0, 0), (0, 100), (-100, 100)]), in: g)
        XCTAssertTrue(left[1].instruction.hasPrefix("左轉"), left[1].instruction)
        let back = Directions.steps(for: path(g, [(0, 0), (0, 100), (0, 200), (0, 100)]), in: g)
        XCTAssertEqual(back.count, 2)
        XCTAssertTrue(back[1].instruction.hasPrefix("迴轉折返"), back[1].instruction)
    }

    // MARK: - Overpass 解析與裁切

    func testOverpassParsingAppliesRoadFilter() throws {
        let c = coords([(0, 0), (100, 0), (200, 0), (0, 100), (0, 200)])
        func node(_ id: Int, _ c: CLLocationCoordinate2D) -> String {
            #"{"type":"node","id":\#(id),"lat":\#(c.latitude),"lon":\#(c.longitude)}"#
        }
        let json = """
        {"elements":[
          {"type":"way","id":1,"nodes":[1,2,3],"tags":{"highway":"residential","name":"中正路"}},
          {"type":"way","id":2,"nodes":[1,4],"tags":{"highway":"service","access":"private"}},
          {"type":"way","id":3,"nodes":[4,5],"tags":{"highway":"trunk","motorroad":"yes"}},
          \(c.enumerated().map { node($0.offset + 1, $0.element) }.joined(separator: ","))
        ]}
        """
        let box = OverpassClient.BoundingBox(south: c[0].latitude - 0.01, west: c[0].longitude - 0.01,
                                             north: c[0].latitude + 0.01, east: c[0].longitude + 0.01)
        let g = try OverpassClient.parse(Data(json.utf8), box: box)
        XCTAssertEqual(g.nodeCount, 3, "私人道路和快速公路都要排除")
        XCTAssertEqual(g.edgeCount, 2)
        XCTAssertEqual(g.pathLength([0, 1, 2]), 200, accuracy: 1)
        XCTAssertEqual(g.name(of: try XCTUnwrap(g.edge(from: 0, to: 1))), "中正路")
    }

    func testTemporaryServerErrorsShowBusyMessage() {
        let busy = "地圖資料伺服器忙碌中，請稍後再試。"
        for code in [429, 502, 503, 504] {
            XCTAssertEqual(OverpassClient.ClientError.http(code).errorDescription, busy, "HTTP \(code)")
        }
        XCTAssertEqual(OverpassClient.ClientError.http(400).errorDescription, "下載道路資料失敗（HTTP 400）。")
    }

    func testGraphClipsRoadsFarOutsideBounds() {
        // 一條從 -5 km 延伸到 +5 km 的路，但資料範圍只有中間 ±200 m
        let xs: [Double] = [-5_000, -3_000, -100, 0, 100, 3_000, 5_000]
        var nodes: [Int64: CLLocationCoordinate2D] = [:]
        for (i, x) in xs.enumerated() { nodes[Int64(i)] = proj.coordinate(XY(x, 0)) }
        let sw = proj.coordinate(XY(-200, -200)), ne = proj.coordinate(XY(200, 200))
        let g = RoadGraph(projection: proj, nodes: nodes,
                          ways: [RawWay(nodeIDs: Array(0..<Int64(xs.count)), penalty: 1, name: "")],
                          bounds: (sw.latitude, sw.longitude, ne.latitude, ne.longitude))
        // 和範圍有重疊的路段（-3000→-100、…、100→3000）保留，最外面兩段丟掉
        XCTAssertEqual(g.nodeCount, 5)
        XCTAssertEqual(g.edgeCount, 4)
    }
}
