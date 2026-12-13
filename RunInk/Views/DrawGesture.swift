import SwiftUI
import UIKit

/// 手繪用的手勢：一根手指畫圖，兩根手指照常移動、縮放、旋轉地圖。
///
/// 做法：地圖自己的手勢都要等這個手勢「失敗」才能開始。
/// 一根手指按下後先等一下，確定只有一根手指、而且真的在移動才開始畫；
/// 這段時間內放下第二根手指，這個手勢就失敗，交給地圖去移動。
struct DrawGesture: UIGestureRecognizerRepresentable {
    var isEnabled: Bool
    /// 手指的位置（視窗座標，等於 SwiftUI 的 .global）
    var onChanged: (CGPoint) -> Void
    var onEnded: () -> Void
    /// 這一筆不算（例如剛開始畫就放下第二根手指，其實是想移動地圖）
    var onCancelled: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }


    func makeUIGestureRecognizer(context: Context) -> OneFingerDrawRecognizer {
        let r = OneFingerDrawRecognizer()
        r.delegate = context.coordinator
        r.isEnabled = isEnabled
        return r
    }

    func updateUIGestureRecognizer(_ recognizer: OneFingerDrawRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: OneFingerDrawRecognizer, context: Context) {
        switch recognizer.state {
        case .began:
            // 開始畫之前等待的那段路也要算進去，筆畫才不會少一截
            // 視窗座標就是 SwiftUI 的 .global 座標
            for p in recognizer.takeBufferedPoints() { onChanged(p) }
            onChanged(recognizer.location(in: nil))
        case .changed:
            onChanged(recognizer.location(in: nil))
        case .ended:
            onEnded()
        case .cancelled, .failed:
            onCancelled()
        default:
            break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        /// 地圖的拖動、縮放、旋轉、點兩下放大，都要等畫圖手勢失敗才能開始
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
            g.isEnabled && other !== g
        }
    }
}

/// 只認一根手指的拖動。
final class OneFingerDrawRecognizer: UIGestureRecognizer {
    /// 確定要開始畫的條件：移動超過這個距離（點）而且按下超過這段時間（秒）
    static let startDistance: CGFloat = 6
    static let startDelay: TimeInterval = 0.08
    /// 開始畫之後這麼快就放下第二根手指，當作是想移動地圖，這一筆不算
    static let shortStrokeDuration: TimeInterval = 0.35

    private var touch: UITouch?
    private var startTime: TimeInterval = 0
    private var startPoint: CGPoint = .zero
    private var beganTime: TimeInterval = 0
    private var buffered: [CGPoint] = []

    func takeBufferedPoints() -> [CGPoint] {
        defer { buffered = [] }
        return buffered
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if touch != nil || touches.count > 1 {
            // 第二根手指：還沒開始畫就讓給地圖；已經在畫就結束這一筆（太短的話不算）
            switch state {
            case .possible:
                state = .failed
            case .began, .changed:
                state = event.timestamp - beganTime < Self.shortStrokeDuration ? .cancelled : .ended
            default:
                break
            }
            return
        }
        touch = touches.first
        startTime = event.timestamp
        startPoint = location(in: view)
        buffered = [location(in: nil)]
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch, touches.contains(touch) else { return }
        let p = touch.location(in: view)
        switch state {
        case .possible:
            buffered.append(touch.location(in: nil))
            if hypot(p.x - startPoint.x, p.y - startPoint.y) >= Self.startDistance,
               event.timestamp - startTime >= Self.startDelay {
                beganTime = event.timestamp
                buffered.removeLast()   // 目前這一點由 .began 本身回報
                state = .began
            }
        case .began, .changed:
            state = .changed
        default:
            break
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch, touches.contains(touch) else { return }
        // 只點一下沒有移動：不算一筆，讓地圖的按鈕照常可以按
        state = state == .possible ? .failed : .ended
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        state = state == .possible ? .failed : .cancelled
    }

    override func reset() {
        super.reset()
        touch = nil
        buffered = []
    }
}
