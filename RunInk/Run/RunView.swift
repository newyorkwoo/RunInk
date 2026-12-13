import SwiftUI
import MapKit
import CoreTransferable
import UniformTypeIdentifiers

struct RunView: View {
    let route: PlannedRoute
    @Environment(\.dismiss) private var dismiss
    @State private var tracker = RunTracker()
    @State private var follower: RouteFollower
    @State private var status: RouteFollower.Status?
    @State private var autoPause = true
    @State private var autoPaused = false
    @State private var confirmFinish = false
    @State private var showPermissionAlert = false
    @State private var camera: MapCameraPosition = .userLocation(followsHeading: false, fallback: .automatic)
    @State private var voice = VoiceGuide()
    @State private var voiceOn = true
    @State private var cues: RouteVoiceCues
    /// 導航到第 1 筆起點（還沒開始記錄時）
    @State private var approach: ApproachNavigator?

    init(route: PlannedRoute) {
        self.route = route
        _follower = State(initialValue: RouteFollower(route: route))
        _cues = State(initialValue: RouteVoiceCues(route: route))
        _approach = State(initialValue: route.strokes.first?.coordinates.first.map { ApproachNavigator(target: $0) })
    }

    var body: some View {
        NavigationStack {
            // 面板放在地圖的底部安全區域：跟隨目前位置時，位置會置中在面板上方看得到的範圍
            Map(position: $camera) {
                RouteMapContent(route: route, opacity: 0.45)
                // 走去起點的步行路線
                if tracker.state == .idle, let r = approach?.route {
                    MapPolyline(r.polyline).stroke(.blue, style: StrokeStyle(lineWidth: 5, lineCap: .round, dash: [1, 9]))
                }
                ForEach(Array(tracker.segments.enumerated()), id: \.offset) { _, seg in
                    MapPolyline(coordinates: seg.map(\.coordinate)).stroke(.orange, lineWidth: 6)
                }
                UserAnnotation()
            }
            .mapControls {
                MapUserLocationButton()
                MapCompass()
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                panel.padding()
            }
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("關閉") {
                        if tracker.state == .running || tracker.state == .paused { confirmFinish = true } else { dismiss() }
                    }
                }
            }
            .confirmationDialog("結束這次跑步？", isPresented: $confirmFinish) {
                Button("結束並保留記錄") { tracker.finish() }
                Button("放棄記錄並離開", role: .destructive) { tracker.finish(); dismiss() }
            }
            .alert("需要定位權限", isPresented: $showPermissionAlert) {
                Button("好") {}
            } message: {
                Text("請到「設定 > 隱私權 > 定位服務」允許這個 App 使用定位，才能記錄跑步軌跡。")
            }
        }
        .onAppear {
            approach?.speak = { [voice] in voice.speak($0) }
            tracker.prepare()
        }
        .onDisappear { voice.stop() }
        .onChange(of: voiceOn) { _, on in voice.isEnabled = on }
        .onChange(of: tracker.authorizationDenied, initial: true) { _, denied in
            showPermissionAlert = denied
        }
        .onChange(of: tracker.lastLocation) { _, loc in
            if let loc { handle(loc) }
        }
    }

    private func handle(_ loc: CLLocation) {
        // 還沒開始：導航到第 1 筆起點，到了就自動開始記錄
        if tracker.state == .idle, let approach {
            approach.update(with: loc)
            if approach.arrived { tracker.start() } else { return }
        }
        // 結束後不更新進度
        guard tracker.state == .running || tracker.state == .paused,
              let s = follower.update(with: loc) else { return }
        status = s
        if let text = cues.update(with: s) { voice.speak(text) }
        guard autoPause, tracker.state == .running || (tracker.state == .paused && autoPaused) else { return }
        if case .transit(pausable: true) = follower.legs[s.legIndex].kind {
            if tracker.state == .running { tracker.pause(); autoPaused = true }
        } else if autoPaused {
            tracker.resume(); autoPaused = false
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 10) {
            guidance
            HStack(alignment: .firstTextBaseline) {
                Text(km(tracker.distance)).font(.title2.monospacedDigit().bold())
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(duration(tracker.elapsed(at: ctx.date))).font(.title2.monospacedDigit())
                }
            }
            Toggle("移動段自動暫停記錄", isOn: $autoPause).font(.subheadline)
            Toggle("語音導航", isOn: $voiceOn).font(.subheadline)
            controls
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private var guidance: some View {
        if let s = status {
            switch follower.legs[s.legIndex].kind {
            case .draw(let label, let color):
                Label("正在畫「\(label)」・這段還剩 \(Int(s.remainingInLeg)) m", systemImage: "pencil.line")
                    .foregroundStyle(RoutePalette.color(color))
            case .transit(let pausable):
                Label(pausable ? "移動段・還剩 \(Int(s.remainingInLeg)) m（可暫停記錄）"
                               : "沿已畫的線移動・還剩 \(Int(s.remainingInLeg)) m",
                      systemImage: "arrow.forward")
                    .foregroundStyle(.secondary)
            }
            if s.offRoute > 40 {
                Label("偏離路線 \(Int(s.offRoute)) m", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        } else if tracker.state == .idle, let approach, let d = approach.distanceToTarget {
            Label("前往第 1 筆起點・還有 \(Int(d)) m", systemImage: "figure.walk")
                .font(.headline)
            if let text = approach.currentInstruction {
                Text(text).font(.subheadline)
            }
            Text("到了會自動開始記錄，也可以直接按「開始」。").font(.caption).foregroundStyle(.secondary)
        } else {
            Text("到第 1 筆的起點（地圖上標著 1 的圓點）會自動開始記錄，也可以直接按「開始」。").font(.subheadline)
        }
    }

    @ViewBuilder
    private var controls: some View {
        switch tracker.state {
        case .idle:
            Button { approach?.stop(); tracker.start() } label: { Label("開始", systemImage: "play.fill").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
        case .running:
            HStack {
                Button { tracker.pause(); autoPaused = false } label: { Label("暫停", systemImage: "pause.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
                Button(role: .destructive) { confirmFinish = true } label: { Label("結束", systemImage: "stop.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
            }
        case .paused:
            HStack {
                Button { tracker.resume(); autoPaused = false } label: { Label("繼續", systemImage: "play.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent)
                Button(role: .destructive) { confirmFinish = true } label: { Label("結束", systemImage: "stop.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.bordered)
            }
        case .finished:
            HStack {
                ShareLink(item: RecordedGPX(segments: tracker.segments, name: "\(route.title) 跑步記錄"),
                          preview: SharePreview("\(route.title) 跑步記錄.gpx")) {
                    Label("匯出軌跡 GPX", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                Button("完成") { dismiss() }.buttonStyle(.bordered)
            }
        }
    }

    private func duration(_ t: TimeInterval) -> String {
        let s = Int(t)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

struct RecordedGPX: Transferable {
    let segments: [[CLLocation]]
    let name: String

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(filenameExtension: "gpx", conformingTo: .xml) ?? .xml) { r in
            SentTransferredFile(try GPXExporter.writeTemporaryFile(GPXExporter.gpx(recorded: r.segments, name: r.name), name: r.name))
        }
    }
}
