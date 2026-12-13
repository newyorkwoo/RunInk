import XCTest
import CoreLocation
@testable import RunInk

/// 語音提示的時機（不需要 GPS、不會真的發聲）。
final class VoiceGuideTests: XCTestCase {
    private let center = CLLocationCoordinate2D(latitude: 23.86, longitude: 121.50)

    private func makeGrid() -> RoadGraph {
        let proj = LocalProjection(center: center)
        var nodes: [Int64: CLLocationCoordinate2D] = [:]
        func id(_ i: Int, _ j: Int) -> Int64 { Int64(i * 1000 + j) }
        for i in 0..<21 { for j in 0..<21 { nodes[id(i, j)] = proj.coordinate(XY(Double(i - 10) * 100, Double(j - 10) * 100)) } }
        var ways: [RawWay] = []
        for i in 0..<21 { ways.append(RawWay(nodeIDs: (0..<21).map { id(i, $0) }, penalty: 1, name: "直\(i)路")) }
        for j in 0..<21 { ways.append(RawWay(nodeIDs: (0..<21).map { id($0, j) }, penalty: 1, name: "橫\(j)街")) }
        return RoadGraph(projection: proj, nodes: nodes, ways: ways, bounds: (23.8, 121.4, 23.9, 121.6))
    }

    /// 第 1 筆：往北 300 m 再右轉往東 200 m；第 2 筆在別處，中間有移動段
    private func makeRoute() throws -> PlannedRoute {
        let proj = LocalProjection(center: center)
        let a = [XY(0, 0), XY(0, 300), XY(200, 300)].map { proj.coordinate($0) }
        let b = [XY(500, 0), XY(500, -300)].map { proj.coordinate($0) }
        return try ShapePlanner(graph: makeGrid()).snapFreehand([a, b])
    }

    private func status(_ leg: Int, _ d: Double, off: Double = 0) -> RouteFollower.Status {
        RouteFollower.Status(legIndex: leg, distanceInLeg: d, remainingInLeg: 0, offRoute: off)
    }

    func testCuesFollowTheRouteInOrder() throws {
        let route = try makeRoute()
        XCTAssertEqual(route.legs.count, 3)
        var cues = RouteVoiceCues(route: route)

        let start = try XCTUnwrap(cues.update(with: status(0, 0)))
        XCTAssertTrue(start.hasPrefix("開始畫第 1 筆。往北出發，沿直10路跑 300 公尺"), start)
        XCTAssertNil(cues.update(with: status(0, 100)), "直線上不用一直說話")

        // 轉彎前 25 公尺提示
        XCTAssertNil(cues.update(with: status(0, 270)))
        let turn = try XCTUnwrap(cues.update(with: status(0, 276)))
        XCTAssertEqual(turn, "前方 25 公尺，右轉，沿橫13街跑 200 公尺")

        // 進入移動段
        let transit = try XCTUnwrap(cues.update(with: status(1, 0)))
        XCTAssertTrue(transit.hasPrefix("第 1 筆完成。接下來是移動段，記錄會自動暫停。"), transit)

        // GPS 中斷一陣子直接跳到第 2 筆後段：只說最新的那一句，不會一次念一大串
        let jumped = try XCTUnwrap(cues.update(with: status(2, 10)))
        XCTAssertTrue(jumped.hasPrefix("開始畫第 2 筆。"), jumped)
        XCTAssertNil(cues.update(with: status(2, 100)))

        let end = try XCTUnwrap(cues.update(with: status(2, 290)))
        XCTAssertTrue(end.hasPrefix("到達終點"), end)
        XCTAssertTrue(cues.isFinished)
        XCTAssertNil(cues.update(with: status(2, 300)))
    }

    func testOffRouteWarningIsThrottled() throws {
        var cues = RouteVoiceCues(route: try makeRoute())
        _ = cues.update(with: status(0, 0))
        let t0 = Date()
        XCTAssertEqual(cues.update(with: status(0, 50, off: 60), now: t0), "偏離路線 60 公尺，請回到路線上。")
        XCTAssertNil(cues.update(with: status(0, 50, off: 70), now: t0.addingTimeInterval(10)))
        XCTAssertNotNil(cues.update(with: status(0, 50, off: 70), now: t0.addingTimeInterval(31)))
        XCTAssertNil(cues.update(with: status(0, 60, off: 10), now: t0.addingTimeInterval(100)))
    }

    func testSpokenDistanceAndDirection() {
        XCTAssertEqual(ApproachNavigator.spokenDistance(347), "350 公尺")
        XCTAssertEqual(ApproachNavigator.spokenDistance(1_260), "1.3 公里")
        let here = CLLocationCoordinate2D(latitude: 25.0, longitude: 121.5)
        XCTAssertEqual(ApproachNavigator.compass(from: here, to: CLLocationCoordinate2D(latitude: 25.01, longitude: 121.5)), "北")
        XCTAssertEqual(ApproachNavigator.compass(from: here, to: CLLocationCoordinate2D(latitude: 24.99, longitude: 121.49)), "西南")
    }
}
