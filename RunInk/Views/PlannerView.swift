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
            // 面板放在地圖的底部安全區域：地圖照樣畫在面板後面，
            // 但縮放到路線時只會用面板上方看得到的範圍，路線不會被面板蓋住
            map
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 10) {
                        if !vm.candidates.isEmpty && !vm.isDrawing { candidatePanel }
                        controlPanel
                    }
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
            Map(position: $vm.camera, interactionModes: vm.isDrawing ? [] : .all) {
                UserAnnotation()
                if let r = vm.selected, !vm.isDrawing {
                    RouteMapContent(route: r)
                }
                ForEach(Array(vm.drawnStrokes.enumerated()), id: \.offset) { _, s in
                    MapPolyline(coordinates: s).stroke(.yellow, lineWidth: 4)
                }
                if vm.currentStroke.count > 1 {
                    MapPolyline(coordinates: vm.currentStroke).stroke(.yellow, lineWidth: 4)
                }
            }
            .mapStyle(vm.satellite ? .hybrid : .standard)
            .mapControls {
                MapUserLocationButton()
                MapCompass()
                MapScaleView()
            }
            .onMapCameraChange(frequency: .onEnd) { vm.visibleRegion = $0.region }
            .overlay {
                if vm.isDrawing {
                    Color.white.opacity(0.01)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { v in
                                    if let c = proxy.convert(v.location, from: .local) { vm.addDrawPoint(c) }
                                }
                                .onEnded { _ in vm.endStroke() }
                        )
                }
            }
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
                Text("會在目前地圖畫面中找最貼合道路的位置。支援 \(StrokeFont.supportedCharacters)。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button { vm.planText() } label: {
                    Label("規劃路線", systemImage: "wand.and.stars").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isBusy)
            } else {
                HStack {
                    Button(vm.isDrawing ? "完成繪圖" : "開始畫") {
                        if vm.isDrawing { vm.endStroke() }
                        vm.isDrawing.toggle()
                    }
                    .buttonStyle(.bordered)
                    Button("復原") { vm.undoStroke() }.disabled(vm.drawnStrokes.isEmpty)
                    Button("清除", role: .destructive) { vm.clearDrawing() }.disabled(vm.drawnStrokes.isEmpty)
                }
                Text(vm.isDrawing
                     ? "用手指在地圖上畫，可以分好幾筆。畫圖時地圖不能拖動。"
                     : "先把地圖移到要跑的地方，再按「開始畫」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button { vm.snapDrawing() } label: {
                    Label("貼合道路", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.drawnStrokes.isEmpty || vm.isBusy)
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
            if vm.candidates.count > 1 {
                Picker("方案", selection: $vm.selectedIndex) {
                    ForEach(vm.candidates.indices, id: \.self) { Text("方案 \($0 + 1)").tag($0) }
                }
                .pickerStyle(.segmented)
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
        .onChange(of: vm.selectedIndex) { _, _ in
            if let r = vm.selected { vm.focus(on: r) }
        }
    }
}

/// 在地圖上畫出規劃好的路線：彩色實線 = 要畫的字，灰色虛線 = 移動段。
struct RouteMapContent: MapContent {
    let route: PlannedRoute
    var opacity = 1.0

    var body: some MapContent {
        ForEach(route.transits) { t in
            MapPolyline(coordinates: t.coordinates)
                .stroke(.gray.opacity(opacity), style: StrokeStyle(lineWidth: 3, dash: t.overlapsDrawing ? [2, 4] : [8, 6]))
        }
        ForEach(route.strokes) { s in
            MapPolyline(coordinates: s.coordinates)
                .stroke(RoutePalette.color(s.glyphIndex).opacity(opacity), lineWidth: 5)
        }
        ForEach(route.strokes.filter { !$0.coordinates.isEmpty }) { s in
            Annotation(s.label, coordinate: s.coordinates[0]) {
                Circle()
                    .fill(RoutePalette.color(s.glyphIndex))
                    .frame(width: 14, height: 14)
                    .overlay(Circle().stroke(.white, lineWidth: 2))
            }
        }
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
