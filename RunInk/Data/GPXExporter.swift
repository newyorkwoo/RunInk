import Foundation
import CoreLocation

enum GPXExporter {
    /// 規劃好的路線：一條完整路線（含移動段，給導航 App 用）＋每一段各自一條。
    static func gpx(for route: PlannedRoute) -> String {
        var s = header(name: route.title)
        for stroke in route.strokes {
            if let c = stroke.coordinates.first {
                s += "  <wpt lat=\"\(fmt(c.latitude))\" lon=\"\(fmt(c.longitude))\"><name>\(escape(stroke.label)) 起點</name></wpt>\n"
            }
        }
        var full: [CLLocationCoordinate2D] = []
        for leg in route.legs {
            full += full.isEmpty ? leg.coordinates : Array(leg.coordinates.dropFirst())
        }
        s += track(name: "\(route.title) 完整路線", segments: [full])
        for stroke in route.strokes {
            s += track(name: stroke.label, segments: [stroke.coordinates])
        }
        return s + "</gpx>\n"
    }

    /// 實際跑步記錄（暫停處會分成不同 segment）。
    static func gpx(recorded segments: [[CLLocation]], name: String) -> String {
        var s = header(name: name)
        s += "  <trk><name>\(escape(name))</name>\n"
        let iso = ISO8601DateFormatter()
        for seg in segments where !seg.isEmpty {
            s += "    <trkseg>\n"
            for l in seg {
                s += "      <trkpt lat=\"\(fmt(l.coordinate.latitude))\" lon=\"\(fmt(l.coordinate.longitude))\">"
                s += "<ele>\(String(format: "%.1f", l.altitude))</ele><time>\(iso.string(from: l.timestamp))</time></trkpt>\n"
            }
            s += "    </trkseg>\n"
        }
        s += "  </trk>\n</gpx>\n"
        return s
    }

    static func writeTemporaryFile(_ gpx: String, name: String) throws -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(safe).gpx")
        try gpx.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private static func header(name: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="RunInk" xmlns="http://www.topografix.com/GPX/1/1">
          <metadata><name>\(escape(name))</name><copyright author="OpenStreetMap contributors"><license>https://opendatacommons.org/licenses/odbl/</license></copyright></metadata>

        """
    }

    private static func track(name: String, segments: [[CLLocationCoordinate2D]]) -> String {
        var s = "  <trk><name>\(escape(name))</name>\n"
        for seg in segments {
            s += "    <trkseg>\n"
            for c in seg { s += "      <trkpt lat=\"\(fmt(c.latitude))\" lon=\"\(fmt(c.longitude))\"/>\n" }
            s += "    </trkseg>\n"
        }
        return s + "  </trk>\n"
    }

    private static func fmt(_ v: Double) -> String { String(format: "%.7f", v) }

    private static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
