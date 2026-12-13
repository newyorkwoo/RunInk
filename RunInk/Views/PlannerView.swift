import SwiftUI
import MapKit
import CoreLocation
import CoreTransferable
import UniformTypeIdentifiers

struct PlannerView: View {
    @State private var vm = PlannerViewModel()
    @State private var showDetail = false
    @State private var runRoute: PlannedRoute?
    /// 只用來請求定位權限；地圖上的目前位置由 MapKit 自己處理，不必一直開著 GPS
    @State private var locationPermission = CLLocationManager()

    var body: some View {
        NavigationStack {
            // 控制面板放在地圖的底部安全區域：地圖照樣畫在面板後面，置中、定位按鈕都以面板上方為準。
            // 候選方案面板則「浮」在地圖上：它出現或消失時地圖不會跟著移動，
            // 規劃前已經把它的位置留出來，路線不會被它蓋住。
            map
                .overlay(alignment: .bottom) {
                    if !vm.candidates.isEmpty && !vm.isDrawing {
                        candidatePanel
                            .padding(.horizontal)
                            .padding(.bottom, PlannerViewModel.candidatePanelGap)
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    controlPanel
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }
            .navigationTitle("跑字 RunInk")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { vm.satellite.toggle() } label: {
                        Image(systemName: vm.satellite ? "map" : "globe.asia.australia")
                    }
                    .accessibilityLabel(vm.satellite ? "標準地圖" : "衛星地圖")
                }
            }
            .sheet(isPresented: $showDetail) {
                if let r = vm.selected { RouteDetailView(route: r) }
            }
            .fullScreenCover(item: $runRoute) { RunView(route: $0) }
            .onAppear { locationPermission.requestWhenInUseAuthorization() }
        }
    }

    // MARK: 地圖

    private var map: some View {
        MapReader { proxy in
            Map(position: $vm.camera) {
                UserAnnotation()
                if let r = vm.selected, !vm.isDrawing {
                    RouteMapContent(route: r, playback: vm.playback, playbackDistance: vm.playbackDistance)
                }
                // 手指畫的線淡淡的留著當參考，貼合道路後的線畫在上面
                ForEach(vm.drawnStrokes) { s in
                    if let snapped = s.snapped {
                        MapPolyline(coordinates: s.raw).stroke(.yellow.opacity(0.5), lineWidth: 2)
                        MapPolyline(coordinates: snapped).stroke(.orange, lineWidth: 5)
                    } else {
                        MapPolyline(coordinates: s.raw).stroke(.yellow, lineWidth: 4)
                    }
                }
                if vm.currentStroke.count > 1 {
                    MapPolyline(coordinates: vm.currentStroke)
                        .stroke(.yellow.opacity(vm.currentSnapped.count > 1 ? 0.5 : 1), lineWidth: vm.currentSnapped.count > 1 ? 2 : 4)
                }
                if vm.currentSnapped.count > 1 {
                    MapPolyline(coordinates: vm.currentSnapped).stroke(.orange, lineWidth: 5)
                }
            }
            .mapStyle(vm.satellite ? .hybrid : .standard)
            .mapControls {
                MapUserLocationButton()
                MapCompass()
                MapScaleView()
            }
            .onMapCameraChange(frequency: .onEnd) { vm.mapCameraChanged($0) }
            // 地圖看得到的部分在螢幕上的位置；螢幕上的點都用整個螢幕的座標換成經緯度
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { vm.mapFrame = $0 }
            .onAppear { vm.coordinateAt = { proxy.convert($0, from: .global) } }
            // 畫圖時：一根手指畫，兩根手指照常移動、縮放、旋轉地圖
            .gesture(DrawGesture(
                isEnabled: vm.isDrawing,
                onChanged: { p in
                    if let c = proxy.convert(p, from: .global) { vm.addDrawPoint(c) }
                },
                onEnded: { vm.endStroke() },
                onCancelled: { vm.cancelStroke() }))
        }
    }

    // MARK: 控制面板

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("模式", selection: $vm.mode) {
                ForEach(PlannerViewModel.Mode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(vm.isBusy)

            if vm.mode == .text {
                HStack {
                    TextField("要跑的文字，例如 307", text: $vm.text)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                    Picker("大小", selection: $vm.size) {
                        ForEach(ShapeSize.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 120)
                }
                Toggle("自動旋轉，配合當地道路方向", isOn: $vm.allowRotation)
                    .font(.subheadline)
                Text("先移動、縮放、旋轉地圖，框出要跑的範圍：字會排滿面板上方看得到的畫面（大／中／小 = 填滿的程度），字的上方朝畫面上方。支援 \(StrokeFont.supportedCharacters)。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button { vm.planText() } label: {
                    Label("規劃路線", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy)
            } else {
                HStack {
                    if vm.isDrawing {
                        Button { vm.finishDrawing() } label: {
                            Label("完成", systemImage: "checkmark").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button { vm.startDrawing() } label: {
                            Label("開始畫", systemImage: "scribble").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(vm.isBusy)
                    }
                    Button("復原") { vm.undoStroke() }
                        .buttonStyle(.bordered)
                        .disabled(vm.drawnStrokes.isEmpty)
                    Button("清除", role: .destructive) { vm.clearDrawing() }
                        .buttonStyle(.bordered)
                        .disabled(vm.drawnStrokes.isEmpty)
                }
                Text(vm.isDrawing
                     ? "一根手指畫圖，畫的線會即時貼到道路上（橘色）；兩根手指移動、縮放地圖。可以分好幾筆，畫完按「完成」。"
                     : "先把地圖移到要跑的地方，再按「開始畫」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                // 上次規劃失敗時留著的筆畫：不用重畫，直接再試一次
                if !vm.isDrawing && !vm.drawnStrokes.isEmpty && vm.candidates.isEmpty {
                    Button { vm.snapDrawing() } label: {
                        Label("產生路線", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(vm.isBusy)
                }
            }

            statusView

            Text("道路資料 © OpenStreetMap 貢獻者")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder
    private var statusView: some View {
        switch vm.phase {
        case .idle:
            EmptyView()
        case .loadingRoads:
            HStack {
                ProgressView()
                Text("下載道路資料中…").font(.subheadline)
                Spacer()
                Button("取消") { vm.cancel() }
            }
        case .planning(let p):
            HStack {
                ProgressView(value: p)
                Button("取消") { vm.cancel() }
            }
        case .failed(let msg):
            Text(msg).font(.subheadline).foregroundStyle(.red)
        }
    }

    // MARK: 候選路線

    private var candidatePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if vm.candidates.count > 1 {
                    Picker("方案", selection: $vm.selectedIndex) {
                        ForEach(vm.candidates.indices, id: \.self) { Text("方案 \($0 + 1)").tag($0) }
                    }
                    .pickerStyle(.segmented)
                } else {
                    Spacer()
                }
                // 依跑步順序在地圖上再跑一遍
                Button {
                    if vm.playback == nil { vm.playRoute() } else { vm.stopPlayback() }
                } label: {
                    Image(systemName: vm.playback == nil ? "play.fill" : "stop.fill")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(vm.playback == nil ? "播放順序" : "停止播放")
                // 清掉規劃結果，回到選畫面的狀態，可以調整地圖再重新規劃
                Button("清除", role: .destructive) { vm.clearRoutes() }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("清除規劃路線")
            }
            if let r = vm.selected {
                RouteSummary(route: r)
                HStack {
                    Button("逐段路線") { showDetail = true }
                        .buttonStyle(.bordered)
                    ShareLink(item: GPXFile(route: r), preview: SharePreview("\(r.title).gpx")) {
                        Label("GPX", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.bordered)
                    Spacer()
                    Button { runRoute = r } label: { Label("開始跑步", systemImage: "figure.run") }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        // 記下面板高度：下次規劃前先把它的位置留出來，路線才不會被它蓋住
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { vm.candidatePanelHeight = $0 }
    }
}

/// 在地圖上畫出規劃好的路線：彩色實線 = 要畫的字，灰色虛線 = 移動段。
/// 每一筆的起點標上跑步順序（1、2、3…）。
/// 有 playback 時依跑步順序播放：整條路線先淡淡顯示，跑過的部分再畫上去，跑者標記沿著路線移動。
struct RouteMapContent: MapContent {
    let route: PlannedRoute
    var opacity = 1.0
    var playback: RouteProgress?
    var playbackDistance = 0.0

    var body: some MapContent {
        let base = playback == nil ? opacity : opacity * 0.25
        ForEach(route.transits) { t in
            MapPolyline(coordinates: t.coordinates)
                .stroke(.gray.opacity(base), style: transitStyle(pausable: !t.overlapsDrawing))
        }
        ForEach(route.strokes) { s in
            MapPolyline(coordinates: s.coordinates)
                .stroke(RoutePalette.color(s.glyphIndex).opacity(base), lineWidth: 5)
        }
        if let playback {
            ForEach(playback.revealed(at: playbackDistance)) { leg in
                switch leg.kind {
                case .draw(_, let colorIndex):
                    MapPolyline(coordinates: leg.coordinates)
                        .stroke(RoutePalette.color(colorIndex).opacity(opacity), lineWidth: 6)
                case .transit(let pausable):
                    MapPolyline(coordinates: leg.coordinates)
                        .stroke(.gray.opacity(opacity), style: transitStyle(pausable: pausable, width: 4))
                }
            }
        }
        ForEach(Array(route.strokes.enumerated()).filter { !$0.element.coordinates.isEmpty }, id: \.element.id) { k, s in
            Annotation(s.label, coordinate: s.coordinates[0]) {
                Text("\(k + 1)")
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .frame(minWidth: 20, minHeight: 20)
                    .background(Circle().fill(RoutePalette.color(s.glyphIndex)))
                    .overlay(Circle().stroke(.white, lineWidth: 2))
                    .opacity(opacity)
                    .accessibilityLabel("第 \(k + 1) 段起點")
            }
        }
        if let end = route.strokes.last?.coordinates.last {
            Annotation("終點", coordinate: end) {
                Image(systemName: "flag.checkered")
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.black))
                    .overlay(Circle().stroke(.white, lineWidth: 2))
                    .opacity(opacity)
            }
        }
        if let playback, let p = playback.position(at: playbackDistance) {
            Annotation("", coordinate: p.coordinate) {
                Image(systemName: "figure.run")
                    .font(.footnote.bold())
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(runnerColor(p.kind)))
                    .overlay(Circle().stroke(.white, lineWidth: 2))
                    .shadow(radius: 2)
            }
        }
    }

    private func transitStyle(pausable: Bool, width: CGFloat = 3) -> StrokeStyle {
        StrokeStyle(lineWidth: width, dash: pausable ? [8, 6] : [2, 4])
    }

    private func runnerColor(_ kind: PlannedRoute.Leg.Kind) -> Color {
        if case .draw(_, let i) = kind { return RoutePalette.color(i) }
        return .gray
    }
}

struct RouteSummary: View {
    let route: PlannedRoute

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("畫字 \(km(route.drawingLength))・移動段 \(km(route.transitLength))")
                .font(.headline)
            Text(route.needsNoPause
                 ? "移動段都跑在已畫的線上，可以一路跑完不用暫停"
                 : "其中 \(km(route.pausableTransitLength)) 建議暫停記錄（地圖上的長虛線）")
                .font(.caption)
            HStack {
                if let h = route.letterHeight { Text("字高約 \(Int(h)) m") }
                Text("與形狀平均偏差 \(Int(route.worstMeanDeviation)) m")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

func km(_ m: Double) -> String { String(format: "%.1f km", m / 1000) }

/// 分享時才產生 GPX 檔。
struct GPXFile: Transferable {
    let route: PlannedRoute

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(filenameExtension: "gpx", conformingTo: .xml) ?? .xml) { file in
            SentTransferredFile(try GPXExporter.writeTemporaryFile(GPXExporter.gpx(for: file.route), name: file.route.title))
        }
    }
}
