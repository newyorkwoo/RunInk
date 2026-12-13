# 跑字 RunInk — 用跑步在地圖上畫圖（iPhone App）

客戶用手指在地圖上**畫出圖形**，App 會即時把它貼到實際道路上，規劃一條避開私人道路的跑步路線。跑完後，運動軌跡在地圖上就是那個圖形。

## 功能（第一版）

| 功能 | 說明 |
|---|---|
| 手繪圖形 | 一根手指在地圖上畫圖形（可分多筆），畫的線即時貼合實際道路；兩根手指移動、縮放、旋轉地圖 |
| 依順序播放 | 規劃好後在地圖上依跑步順序播放路線，每一筆起點標上順序號碼，終點標上旗子 |
| 避開私人道路 | 依 OpenStreetMap 的 `access` / `foot` / `service` 標記排除私人、禁止步行、車道與停車場通道，也不走高速公路 |
| 不必暫停的移動段 | 自動判斷筆畫之間的移動是否跑在已畫的線上，是的話可以一路跑完不用暫停 |
| 逐段路線說明 | 「左轉，沿魚塘路跑 375 m（往東南）」 |
| 跑步記錄 | GPS 背景記錄、目前在畫哪一筆、這段還剩多遠、偏離路線警示、移動段自動暫停 |
| 匯出 | 規劃路線與實際跑步軌跡都能匯出 GPX（可匯入 Strava、Garmin、WorkOutDoors…） |

## 在 Mac 上建置

需要：macOS、Xcode 16 以上、一支 iOS 18 以上的 iPhone。

1. 安裝 XcodeGen（用來產生 Xcode 專案檔）：
   ```bash
   brew install xcodegen
   ```
2. 在專案資料夾產生專案並打開：
   ```bash
   cd RunInk && xcodegen generate && open RunInk.xcodeproj
   ```
3. 在 Xcode 點選 RunInk target → **Signing & Capabilities**，選你的 Team，並把 Bundle Identifier 改成你自己的（例如 `com.你的公司.runink`）。
4. 接上 iPhone，選它當執行裝置，按 ⌘R。
5. 按 ⌘U 執行單元測試（用人工棋盤路網測試規劃演算法，不需要網路）。

> 不想裝 XcodeGen 也可以：在 Xcode 建立新的 iOS App 專案（SwiftUI、iOS 18），把 `RunInk/` 底下的 Swift 檔拖進去，再到 Info 頁加上 `project.yml` 裡列的定位權限說明與 Background Modes → Location updates。

## 使用方式

1. 把地圖移到要跑的地方，按「開始畫」，App 會下載這一帶的道路資料。
2. 一根手指在地圖上畫（可以畫好幾筆），畫的線會即時貼到道路上（橘色）；兩根手指移動、縮放地圖。
3. 按「完成」產生路線，地圖會依跑步順序播放一次（▶ 可以重播）。
4. 按「逐段路線」看轉彎說明；按「GPX」分享到其他 App。
5. 按「開始移動」，到第 1 筆的起點（標著 1 的圓點）後按「開始」。

## 程式結構

```
RunInk/
├── App/RunInkApp.swift      進入點
├── Planner/                         規劃核心（純演算法，可單元測試）
│   ├── Geometry.swift               平面座標、投影、距離、簡化線條
│   ├── RoadGraph.swift              路網、空間索引、A* 找路
│   ├── ShapePlanner.swift           手繪筆畫 → 對齊路口 → 找路 → 移動段
│   ├── Directions.swift             逐段轉彎說明
│   ├── PlannedRoute.swift           規劃結果的資料結構
│   └── RouteProgress.swift          依跑步順序播放路線
├── Data/
│   ├── OverpassClient.swift         下載 OpenStreetMap 道路 + 私人道路篩選規則（RoadFilter）
│   └── GPXExporter.swift            GPX 匯出
├── Run/
│   ├── RunTracker.swift             GPS 記錄、路線跟隨（RouteFollower）
│   └── RunView.swift                跑步畫面
└── Views/                           規劃畫面、手繪手勢、逐段說明
```

## 規劃演算法

1. **路網**：按「開始畫」時下載畫面範圍內所有道路，排除私人、禁止步行的路段，只保留最大的連通路網。大馬路、產業道路加重成本，盡量不走。
2. **即時貼合**：畫圖時在背景把目前這一筆簡化，轉角對齊到最近的路口，用 A* 找路。成本 = 路長 × 道路倍數 × 偏離筆畫的懲罰，所以會盡量沿著畫的線走。
3. **清理**：刪掉不必要的「去了又原路回來」。圖形本身需要的折返（尖端靠近筆畫轉角）會保留。
4. **移動段**：按「完成」後自動調整每一筆的起點和方向，讓移動段最短，並判斷移動段是否完全跑在已畫的線上。

## 正式上架給客戶前要處理

- **道路資料伺服器**：程式預設用公用的 `overpass-api.de`，忙碌時自動重試一次，再改用 `maps.mail.ru` 的公用伺服器。公用伺服器有使用量限制、也常常忙碌，只適合開發測試。客戶多時請自架 Overpass，或改用付費的 OSM 資料服務；改 `OverpassClient.endpoints` 即可。
- **資料授權**：OpenStreetMap 資料是 ODbL 授權，App 內必須標示「© OpenStreetMap 貢獻者」（已加在規劃畫面）。
- **私人道路**：OSM 不一定標記了所有私人道路。App 已提醒客戶出發前確認。可以考慮加上「回報不能走的路段」功能，讓之後的規劃自動避開。
- **安全提示**：規劃會盡量避開大馬路，但移動段仍可能經過，可以在跑步畫面加上提醒。

## 之後可以加的功能

- 語音導航（「100 公尺後右轉」）
- 存進 Apple「健康」App（HealthKit 體能訓練＋路線）
- 鎖定起點（例如從客戶家門口出發）
- 規劃移到伺服器端，網頁版也能用；客戶帳號、分享、付費
