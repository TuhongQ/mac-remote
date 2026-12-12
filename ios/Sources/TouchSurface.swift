import Combine
import SwiftUI
import UIKit

struct TouchSurface: UIViewRepresentable {
    @ObservedObject var remote: RemoteController
    let sensitivity: Double
    let threeFingerDrag: Bool
    let blanked: Bool
    let reveal: () -> Void

    func makeUIView(context: Context) -> SurfaceView {
        SurfaceView(remote: remote)
    }

    func updateUIView(_ view: SurfaceView, context: Context) {
        view.update(sensitivity: sensitivity, threeFingerDrag: threeFingerDrag, blanked: blanked, reveal: reveal)
    }
}

@MainActor
final class SurfaceView: UIView {
    private let remote: RemoteController
    private let imageView = UIImageView()
    private let cursorView = UIImageView()
    private var cursorSubscription: AnyCancellable?
    private var sensitivity: CGFloat = 1
    private var threeFingerDrag = true
    private var blanked = false
    private var reveal: (() -> Void)?
    private var gesture = TrackpadGesture<ObjectIdentifier>()
    private var holdTask: Task<Void, Never>?
    private var dragging = false
    private var scrollStarted = false
    private var direct = false

    init(remote: RemoteController) {
        self.remote = remote
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)
        layer.addSublayer(remote.videoLayer)
        cursorView.isUserInteractionEnabled = false
        cursorView.isAccessibilityElement = false
        addSubview(cursorView)
        cursorSubscription = remote.cursorUpdates.sink { [weak self] in self?.drawCursor() }
        isAccessibilityElement = true
        accessibilityLabel = "遥控触控区"
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        remote.videoLayer.frame = bounds
        CATransaction.commit()
        drawCursor()
    }

    func update(sensitivity: Double, threeFingerDrag: Bool, blanked: Bool, reveal: @escaping () -> Void) {
        self.sensitivity = CGFloat(sensitivity)
        self.reveal = reveal
        let newDirect = remote.showScreen && remote.directTouch && !blanked
        if newDirect != direct || blanked != self.blanked || threeFingerDrag != self.threeFingerDrag || !remote.connected {
            cancelGesture()
        }
        direct = newDirect
        self.blanked = blanked
        self.threeFingerDrag = threeFingerDrag
        accessibilityHint = blanked ? "长按左上角恢复显示" : nil
        accessibilityCustomActions = blanked ? [
            UIAccessibilityCustomAction(name: "恢复显示") { [weak self] _ in
                self?.reveal?()
                return true
            }
        ] : nil
        remote.videoLayer.isHidden = blanked || !remote.showScreen || !remote.useVideo
        imageView.image = !blanked && remote.showScreen && !remote.useVideo ? remote.jpeg : nil
        drawCursor()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil { cancelGesture() }
        super.willMove(toWindow: newWindow)
    }

    private var artworkRect: CGRect? {
        let pixels = remote.videoSize
        guard remote.videoReady, pixels.width > 0, pixels.height > 0,
              bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let size = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    private func normalized(_ point: CGPoint) -> CGPoint? {
        guard let rect = artworkRect, rect.contains(point) else { return nil }
        return CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
    }

    private func drawCursor() {
        guard !blanked, remote.showScreen, let point = remote.cursor.position, let rect = artworkRect else {
            cursorView.isHidden = true
            return
        }
        let artwork = remote.cursorImage ?? Self.defaultCursor
        if cursorView.image?.cgImage !== artwork.artwork {
            cursorView.image = UIImage(cgImage: artwork.artwork)
        }
        let longEdge = max(artwork.size.width, artwork.size.height)
        let displayWidth = remote.cursor.displaySize.width
        let scale = displayWidth > 0 ? rect.width / displayWidth : 1
        let gain = min(max(scale, 18 / longEdge), 56 / longEdge)
        cursorView.frame = CGRect(x: rect.minX + point.x * rect.width - artwork.hotspot.x * gain,
                                  y: rect.minY + point.y * rect.height - artwork.hotspot.y * gain,
                                  width: artwork.size.width * gain, height: artwork.size.height * gain)
        cursorView.isHidden = false
    }

    private static let defaultCursor: ScreenCursorImage = {
        let size = CGSize(width: 15, height: 20)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 2, y: 1.5))
            path.addLine(to: CGPoint(x: 13, y: 12))
            path.addLine(to: CGPoint(x: 8.5, y: 12.5))
            path.addLine(to: CGPoint(x: 11, y: 17.5))
            path.addLine(to: CGPoint(x: 8.5, y: 18.5))
            path.addLine(to: CGPoint(x: 6, y: 13.5))
            path.addLine(to: CGPoint(x: 2.5, y: 16.5))
            path.close()
            path.lineWidth = 1.4
            path.lineJoinStyle = .round
            UIColor.black.setFill()
            UIColor.white.setStroke()
            path.fill()
            path.stroke()
        }
        return ScreenCursorImage(artwork: image.cgImage!, size: size, hotspot: CGPoint(x: 2, y: 1.5))
    }()

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard (remote.connected || blanked), !touches.isEmpty else { return }
        let points = locations(of: touches)
        let corner = blanked && points.count == 1 && points.values.contains {
            $0.x < bounds.minX + 66 && $0.y < bounds.minY + 66
        }
        perform(gesture.begin(points, at: timestamp(of: touches), threeFingerDrag: threeFingerDrag, revealOnHold: corner))
        holdTask?.cancel()
        guard let delay = gesture.holdDelay else { return }
        holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.perform(self.gesture.hold())
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        perform(gesture.move(locations(of: touches), at: timestamp(of: touches)))
        if gesture.holdDelay == nil { holdTask?.cancel() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        holdTask?.cancel()
        perform(gesture.end(touches.map(ObjectIdentifier.init), at: timestamp(of: touches)))
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelGesture()
    }

    private func cancelGesture() {
        holdTask?.cancel()
        holdTask = nil
        perform(gesture.cancel())
    }

    private func locations(of touches: Set<UITouch>) -> [ObjectIdentifier: CGPoint] {
        Dictionary(uniqueKeysWithValues: touches.map { (ObjectIdentifier($0), $0.location(in: self)) })
    }

    private func timestamp(of touches: Set<UITouch>) -> TimeInterval {
        touches.map(\.timestamp).max() ?? ProcessInfo.processInfo.systemUptime
    }

    private func perform(_ actions: [TrackpadAction]) {
        for action in actions {
            switch action {
            case .click(let point, let right):
                let button = right ? "right" : "left"
                if direct {
                    if let position = normalized(point) { remote.placePointer(at: position, button: button) }
                } else {
                    remote.send(["t": "click", "b": button])
                }
            case .move(let delta, let point, let elapsed):
                if direct {
                    if let position = normalized(point) { remote.placePointer(at: position) }
                } else {
                    let speed = hypot(delta.x, delta.y) / elapsed
                    let gain = sensitivity * (1.1 + min(speed / 1200, 2))
                    remote.movePointer(dx: delta.x * gain, dy: delta.y * gain)
                }
            case .press(let anchor):
                if direct {
                    guard let position = normalized(anchor) else { continue }
                    remote.placePointer(at: position)
                }
                remote.send(["t": "down", "b": "left"])
                dragging = true
            case .release:
                if dragging { remote.send(["t": "up", "b": "left"]); dragging = false }
            case .scroll(let delta, let point, let starting):
                if starting {
                    if direct {
                        guard let position = normalized(point) else { continue }
                        remote.placePointer(at: position)
                    }
                    scrollStarted = true
                }
                if scrollStarted {
                    remote.send(["t": "scroll", "dx": delta.x, "dy": delta.y, "p": starting ? 1 : 2])
                }
            case .endScroll:
                if scrollStarted {
                    remote.send(["t": "scroll", "dx": 0, "dy": 0, "p": 4])
                    scrollStarted = false
                }
            case .zoom(let steps):
                for _ in 0..<min(abs(steps), 5) { remote.key(steps > 0 ? "cmd+=" : "cmd+-") }
            case .key(let key):
                remote.key(key)
            case .mission:
                remote.send(["t": "mission"])
            case .reveal:
                reveal?()
            }
        }
    }
}
