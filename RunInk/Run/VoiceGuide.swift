import Foundation
import AVFoundation
import CoreLocation

/// 沿著規劃路線的語音提示：每一段開始、快到轉彎、偏離路線、到達終點。
/// 只決定「什麼時候該說什麼」，不負責發聲，方便單元測試。
struct RouteVoiceCues {
    struct Cue {
        let leg: Int
        /// 這段跑到多遠（公尺）時說
        let at: Double
        let text: String
    }

    /// 轉彎前多少公尺提示
    static let turnLead = 25.0
    /// 離終點多近就算到達
    static let finishRadius = 15.0
    /// 偏離路線多遠才提醒，以及多久提醒一次
    static let offRouteDistance = 40.0
    static let offRouteInterval: TimeInterval = 30

    let cues: [Cue]
    /// 下一個還沒說的提示
    private(set) var next = 0
    private var lastOffRouteWarning: Date?

    init(route: PlannedRoute) {
        let legs = route.legs
        var cues: [Cue] = []
        var strokeNumber = 0
        for (i, leg) in legs.enumerated() {
            let first = leg.steps.first?.speech
            switch leg.kind {
            case .draw:
                strokeNumber += 1
                let intro = strokeNumber == 1 ? "開始畫第 1 筆。" : "開始畫第 \(strokeNumber) 筆。"
                cues.append(Cue(leg: i, at: 0, text: [intro, first].compactMap { $0 }.joined()))
            case .transit(let pausable):
                let intro = "第 \(strokeNumber) 筆完成。接下來是移動段" + (pausable ? "，記錄會自動暫停。" : "，沿著已畫的線走。")
                cues.append(Cue(leg: i, at: 0, text: [intro, first].compactMap { $0 }.joined()))
            }
            for step in leg.steps.dropFirst() {
                cues.append(Cue(leg: i, at: max(0, step.start - Self.turnLead), text: "前方 \(Int(Self.turnLead)) 公尺，\(step.speech)"))
            }
        }
        if let last = legs.indices.last {
            let length = RouteVoiceCues.length(of: legs[last].coordinates)
            cues.append(Cue(leg: last, at: max(0, length - Self.finishRadius),
                            text: "到達終點，圖形畫完了！總共畫了 \(String(format: "%.1f", route.drawingLength / 1000)) 公里。"))
        }
        // 同一段裡依距離排序（轉彎提示可能因為提前量排到段落開頭之前）
        self.cues = cues.enumerated().sorted { ($0.element.leg, $0.element.at, $0.offset) < ($1.element.leg, $1.element.at, $1.offset) }.map(\.element)
    }

    /// 依目前進度回傳該說的話。一次跳過好幾個提示時（例如 GPS 中斷），只說最新的那一個。
    mutating func update(with status: RouteFollower.Status, now: Date = .now) -> String? {
        var due: Cue?
        while next < cues.count {
            let c = cues[next]
            guard c.leg < status.legIndex || (c.leg == status.legIndex && status.distanceInLeg >= c.at) else { break }
            due = c
            next += 1
        }
        if let due { return due.text }
        if status.offRoute > Self.offRouteDistance,
           lastOffRouteWarning.map({ now.timeIntervalSince($0) >= Self.offRouteInterval }) ?? true {
            lastOffRouteWarning = now
            return "偏離路線 \(Int(status.offRoute)) 公尺，請回到路線上。"
        }
        return nil
    }

    var isFinished: Bool { next >= cues.count }

    static func length(of coords: [CLLocationCoordinate2D]) -> Double {
        zip(coords, coords.dropFirst()).reduce(0) { $0 + RouteProgress.distance($1.0, $1.1) }
    }
}

/// 用系統語音念出導航提示。螢幕關著也能說（需要 UIBackgroundModes = audio），
/// 說話時把音樂等其他聲音暫時調小。
@MainActor
final class VoiceGuide: NSObject, AVSpeechSynthesizerDelegate {
    var isEnabled = true {
        didSet { if !isEnabled { synthesizer.stopSpeaking(at: .immediate) } }
    }
    private let synthesizer = AVSpeechSynthesizer()
    private let voice = AVSpeechSynthesisVoice(language: "zh-TW")

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        guard isEnabled else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? session.setActive(true)
        // 還沒說完就排在後面（例如「到達起點」接著「開始畫第 1 筆」）
        let u = AVSpeechUtterance(string: text)
        u.voice = voice
        u.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(u)
    }

    func stop() { synthesizer.stopSpeaking(at: .immediate) }

    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard !self.synthesizer.isSpeaking else { return }
            // 說完把音樂音量還回去
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}
