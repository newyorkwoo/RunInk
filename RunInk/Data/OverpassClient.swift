import Foundation
import CoreLocation

/// 從 OpenStreetMap（Overpass API）下載區域內的道路，並排除私人／禁止步行的道路。
///
/// 注意：公用的 Overpass 伺服器有使用量限制、也常常忙碌，只適合開發測試。
/// 正式上架給客戶使用時，請自架 Overpass 伺服器或使用付費服務，並把 endpoints 改掉。
/// App 畫面上必須標示「© OpenStreetMap 貢獻者」（ODbL 授權要求）。
struct OverpassClient {
    /// 依序嘗試的伺服器：第一台暫時失敗（忙碌、逾時、回錯誤頁）時改用下一台。
    var endpoints = [
        URL(string: "https://overpass-api.de/api/interpreter")!,
        URL(string: "https://maps.mail.ru/osm/tools/overpass/api/interpreter")!,
    ]
    /// 同一台伺服器暫時失敗時，等幾秒後重試（每個數字一次重試）；重試完還是失敗就換下一台。
    var retryDelays: [Double] = [2]
    /// 實際送出請求（測試時換成假的）
    var send: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }

    struct BoundingBox {
        var south: Double, west: Double, north: Double, east: Double

        var center: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: (south + north) / 2, longitude: (west + east) / 2)
        }

        func expanded(byMeters m: Double) -> BoundingBox {
            let dLat = m / 110_540
            let dLon = m / (111_320 * cos(center.latitude * .pi / 180))
            return BoundingBox(south: south - dLat, west: west - dLon, north: north + dLat, east: east + dLon)
        }

        static func around(_ coords: [CLLocationCoordinate2D]) -> BoundingBox? {
            guard let f = coords.first else { return nil }
            var b = BoundingBox(south: f.latitude, west: f.longitude, north: f.latitude, east: f.longitude)
            for c in coords {
                b.south = min(b.south, c.latitude); b.north = max(b.north, c.latitude)
                b.west = min(b.west, c.longitude); b.east = max(b.east, c.longitude)
            }
            return b
        }
    }

    enum ClientError: LocalizedError, Equatable {
        case http(Int)
        /// 回應不是 JSON（例如伺服器壞掉時回傳的 HTML 錯誤頁）
        case badResponse
        /// 伺服器回了 JSON，但查詢中途失敗（逾時、記憶體不足），資料不完整
        case serverError(String)
        /// 每台伺服器都回應太慢
        case timedOut

        /// 暫時性的問題：稍後重試或換一台伺服器通常就好
        var isTemporary: Bool {
            switch self {
            case .http(let code): return [429, 502, 503, 504].contains(code)
            case .badResponse, .serverError, .timedOut: return true
            }
        }

        var errorDescription: String? {
            switch self {
            case .timedOut:
                return "地圖資料伺服器回應太慢，請稍後再試，或把地圖放大一點（範圍小一點）。"
            case .http(let code) where !isTemporary:
                return "下載道路資料失敗（HTTP \(code)）。"
            default:
                // 429 = 請求太多；502／503／504 = 伺服器暫時無法處理；錯誤頁、查詢中途失敗也一樣
                return "地圖資料伺服器忙碌中，請稍後再試。"
            }
        }
    }

    /// 連不上、斷線、逾時：直接換下一台伺服器（同一台重試多半也一樣）
    private static let tryNextServer: Set<URLError.Code> = [
        .timedOut, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .dnsLookupFailed,
    ]

    func fetchRoads(in box: BoundingBox) async throws -> RoadGraph {
        let bbox = "\(box.south),\(box.west),\(box.north),\(box.east)"
        let query = """
        [out:json][timeout:60];
        way["highway"]["area"!="yes"](\(bbox));
        out body;
        >;
        out skel qt;
        """
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+;")
        let body = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).data(using: .utf8)

        var lastError: Error = ClientError.badResponse
        for endpoint in endpoints {
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("RunInk/0.1 (iOS)", forHTTPHeaderField: "User-Agent")   // Overpass 建議標明用戶端
            request.httpBody = body
            request.timeoutInterval = 75

            for attempt in 0...retryDelays.count {
                if attempt > 0 { try await Task.sleep(for: .seconds(retryDelays[attempt - 1])) }
                do {
                    let (data, response) = try await send(request)
                    if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                        throw ClientError.http(http.statusCode)
                    }
                    return try Self.parse(data, box: box)
                } catch let error as ClientError where error.isTemporary {
                    lastError = error   // 同一台再試一次，次數用完就換下一台
                } catch let error as URLError where Self.tryNextServer.contains(error.code) {
                    lastError = error.code == .timedOut ? ClientError.timedOut : error
                    break
                }
                // 其他錯誤（HTTP 400、沒有網路、取消…）換伺服器也沒用，直接往外丟
            }
        }
        throw lastError
    }

    /// 把 Overpass 的 JSON 回應轉成路網（套用 RoadFilter，裁掉範圍外太遠的路段）。
    static func parse(_ data: Data, box: BoundingBox) throws -> RoadGraph {
        // 伺服器壞掉時可能用 HTTP 200 回傳 HTML 錯誤頁
        guard data.first(where: { !$0.isWhitespace }) == UInt8(ascii: "{") else { throw ClientError.badResponse }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        // 查詢中途失敗時 elements 只有一部分，不能拿來規劃
        if let remark = decoded.remark, remark.contains("runtime error") { throw ClientError.serverError(remark) }

        var nodes: [Int64: CLLocationCoordinate2D] = [:]
        var ways: [RawWay] = []
        for el in decoded.elements {
            if el.type == "node", let lat = el.lat, let lon = el.lon {
                nodes[el.id] = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            } else if el.type == "way", let ids = el.nodes, let tags = el.tags,
                      let penalty = RoadFilter.penalty(for: tags) {
                ways.append(RawWay(nodeIDs: ids, penalty: penalty, name: tags["name"] ?? tags["ref"] ?? ""))
            }
        }
        return RoadGraph(projection: LocalProjection(center: box.center), nodes: nodes, ways: ways,
                         bounds: (box.south, box.west, box.north, box.east))
    }

    private struct Response: Decodable {
        let elements: [Element]
        let remark: String?
    }

    private struct Element: Decodable {
        let type: String
        let id: Int64
        let lat: Double?
        let lon: Double?
        let nodes: [Int64]?
        let tags: [String: String]?
    }
}

private extension UInt8 {
    var isWhitespace: Bool { self == 0x20 || self == 0x0A || self == 0x0D || self == 0x09 }
}

/// 哪些路可以跑、哪些要避開。回傳 nil = 排除；數字 = 成本倍數（越大越不想走）。
enum RoadFilter {
    private static let excludedHighways: Set<String> = [
        "motorway", "motorway_link", "construction", "proposed", "raceway", "bus_guideway",
        "abandoned", "platform", "elevator", "escape", "busway", "corridor", "via_ferrata",
    ]
    private static let closedAccess: Set<String> = [
        "private", "no", "customers", "delivery", "agricultural", "forestry", "military", "permit",
    ]
    private static let openFoot: Set<String> = ["yes", "designated", "permissive"]

    static func penalty(for tags: [String: String]) -> Double? {
        guard let hw = tags["highway"], !excludedHighways.contains(hw) else { return nil }
        let foot = tags["foot"] ?? ""
        // use_sidepath = 旁邊有人行道／自行車道，車道本身不該跑
        if foot == "no" || foot == "private" || foot == "use_sidepath" { return nil }
        // 快速道路（台灣的快速公路多半是 trunk + motorroad=yes），行人禁止進入
        if tags["motorroad"] == "yes" { return nil }
        if let access = tags["access"], closedAccess.contains(access), !openFoot.contains(foot) { return nil }
        if let service = tags["service"], ["driveway", "parking_aisle", "private"].contains(service) { return nil }
        if tags["indoor"] == "yes" { return nil }

        switch hw {
        case "trunk", "trunk_link": return 3.0          // 車多，盡量不要沿著跑
        case "primary", "primary_link": return 1.8
        case "secondary", "secondary_link": return 1.3
        case "service": return 1.5
        case "track", "road": return 1.3
        case "steps": return 2.0
        case "cycleway": return 1.2
        default: return 1.0
        }
    }
}
