import Combine
import SwiftUI
import UIKit

struct TouchSurface: UIViewRepresentable {
    @ObservedObject var remote: RemoteController
    let sensitivity: Double
    let threeFingerDrag: Bool
    let blanked: Bool
    let zoomReset: Int
    let monitorsViewport: Bool
    let magnified: (Bool) -> Void
    let reveal: () -> Void

    func makeUIView(context: Context) -> SurfaceView {
        SurfaceView(remote: remote)
    }

    func updateUIView(_ view: SurfaceView, context: Context) {
        view.update(sensitivity: sensitivity, threeFingerDrag: threeFingerDrag, blanked: blanked,
                    zoomReset: zoomReset, monitorsViewport: monitorsViewport, magnified: magnified, reveal: reveal)
    }
}

@MainActor
final class SurfaceView: UIView {
    private let remote: RemoteController
    private let imageView = UIImageView()
    private let cursorView = UIImageView()
    private let scrollRail = ScreenScrollRail()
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
    private var viewport = ScreenViewport()
    private var panningViewport = false
    private var zoomReset = 0
    private var monitorsViewport = false
    private var magnified: ((Bool) -> Void)?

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
        addSubview(scrollRail)
        scrollRail.onWheel = { [weak self] delta, starting in
            guard let self else { return }
            if starting { self.cancelGesture() }
            let distance = min(max(self.bounds.height, 240), 800)
            self.remote.send(["t": "scroll", "dx": 0, "dy": -delta * distance, "p": starting ? 1 : 2])
        }
        scrollRail.onWheelEnd = { [weak self] in
            self?.remote.send(["t": "scroll", "dx": 0, "dy": 0, "p": 4])
        }
        scrollRail.onViewportPosition = { [weak self] progress in
            guard let self, let artwork = self.artworkRect else { return }
            self.viewport.setVerticalProgress(progress, artwork: artwork, bounds: self.bounds)
            self.layoutMedia()
        }
        cursorSubscription = remote.cursorUpdates.sink { [weak self] in self?.drawCursor() }
        isAccessibilityElement = true
        accessibilityLabel = "遥控触控区"
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportViewport()
        let railHeight = min(max(bounds.height * 0.36, 148), 205, max(bounds.height - 12, 0))
        scrollRail.frame = CGRect(x: bounds.maxX - 53, y: bounds.midY - railHeight / 2,
                                  width: 44, height: railHeight)
        layoutMedia()
    }

    func update(sensitivity: Double, threeFingerDrag: Bool, blanked: Bool, zoomReset: Int,
                monitorsViewport: Bool, magnified: @escaping (Bool) -> Void, reveal: @escaping () -> Void) {
        self.sensitivity = CGFloat(sensitivity)
        self.reveal = reveal
        self.magnified = magnified
        if monitorsViewport != self.monitorsViewport {
            self.monitorsViewport = monitorsViewport
            reportViewport()
        }
        if self.zoomReset != zoomReset || !remote.showScreen || !remote.connected || blanked {
            viewport = ScreenViewport()
        }
        self.zoomReset = zoomReset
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
        layoutMedia()
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil { cancelGesture() }
        super.willMove(toWindow: newWindow)
    }

    private func reportViewport() {
        guard monitorsViewport, let screen = window?.screen else { return }
        remote.updateViewport(points: bounds.size, nativeScale: screen.nativeScale)
    }

    private var artworkRect: CGRect? {
        ScreenViewport.aspectFit(remote.videoSize, in: bounds)
    }

    private func layoutMedia() {
        let rect: CGRect
        if let artwork = artworkRect {
            viewport.constrain(artwork: artwork, bounds: bounds)
            rect = viewport.frame(for: artwork)
        } else {
            rect = bounds
        }
        if imageView.frame != rect { imageView.frame = rect }
        if remote.videoLayer.frame != rect {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            remote.videoLayer.frame = rect
            CATransaction.commit()
        }
        drawCursor()
        let position = artworkRect.flatMap { viewport.verticalProgress(artwork: $0, bounds: bounds) }
        scrollRail.update(visible: !blanked && remote.showScreen && remote.videoReady && remote.connected,
                          viewportPosition: position)
    }

    private func normalized(_ point: CGPoint) -> CGPoint? {
        guard remote.videoReady, let artwork = artworkRect else { return nil }
        return viewport.normalized(point, artwork: artwork, bounds: bounds)
    }

    private func keepCursorInView() {
        guard viewport.isMagnified, let artwork = artworkRect, let point = remote.cursor.position else { return }
        let shown = viewport.frame(for: artwork)
        let cursor = CGPoint(x: shown.minX + point.x * shown.width, y: shown.minY + point.y * shown.height)
        let target = bounds.insetBy(dx: bounds.width * 0.17, dy: bounds.height * 0.17)
        let offset = CGPoint(x: min(max(cursor.x, target.minX), target.maxX) - cursor.x,
                             y: min(max(cursor.y, target.minY), target.maxY) - cursor.y)
        if offset != .zero {
            viewport.pan(by: offset, artwork: artwork, bounds: bounds)
            layoutMedia()
        }
    }

    private func drawCursor() {
        guard !blanked, remote.showScreen, remote.videoReady,
              let point = remote.cursor.position, let artwork = artworkRect else {
            cursorView.isHidden = true
            return
        }
        let rect = viewport.frame(for: artwork)
        let drawing = remote.cursorImage ?? Self.defaultCursor
        if cursorView.image?.cgImage !== drawing.artwork {
            cursorView.image = UIImage(cgImage: drawing.artwork)
        }
        let longEdge = max(drawing.size.width, drawing.size.height)
        let displayWidth = remote.cursor.displaySize.width
        let scale = displayWidth > 0 ? rect.width / displayWidth : 1
        let gain = min(max(scale, 18 / longEdge), 56 / longEdge)
        cursorView.frame = CGRect(x: rect.minX + point.x * rect.width - drawing.hotspot.x * gain,
                                  y: rect.minY + point.y * rect.height - drawing.hotspot.y * gain,
                                  width: drawing.size.width * gain, height: drawing.size.height * gain)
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
                    keepCursorInView()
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
                if starting { panningViewport = remote.showScreen && viewport.isMagnified }
                if panningViewport, let artwork = artworkRect {
                    viewport.pan(by: delta, artwork: artwork, bounds: bounds)
                    layoutMedia()
                    continue
                }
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
                panningViewport = false
                if scrollStarted {
                    remote.send(["t": "scroll", "dx": 0, "dy": 0, "p": 4])
                    scrollStarted = false
                }
            case .pinch(let multiplier, let previous, let center, let steps):
                if remote.showScreen {
                    guard remote.videoReady, let artwork = artworkRect else { continue }
                    let wasMagnified = viewport.isMagnified
                    viewport.pinch(by: multiplier, from: previous, to: center, artwork: artwork, bounds: bounds)
                    if wasMagnified != viewport.isMagnified { magnified?(viewport.isMagnified) }
                    layoutMedia()
                } else {
                    for _ in 0..<min(abs(steps), 5) { remote.key(steps > 0 ? "cmd+=" : "cmd+-") }
                }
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
