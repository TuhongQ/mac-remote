import UIKit

/// A relative scroll wheel for the computer. When zoomed, the same rail can
/// also track the vertical position of the portion of the image on screen.
@MainActor
final class ScreenScrollRail: UIView {
    private enum Mode { case computer, viewport }

    var onWheel: ((CGFloat, Bool) -> Void)?
    var onWheelEnd: (() -> Void)?
    var onViewportPosition: ((CGFloat) -> Void)?

    private let slider = UISlider()
    private let modeButton = UIButton(type: .system)
    private var mode: Mode = .computer
    private var viewportPosition: CGFloat?
    private var lastValue: Float = 0.5
    private var dragging = false
    private var wheelActive = false

    init() {
        super.init(frame: .zero)
        isHidden = true
        backgroundColor = UIColor(white: 0.06, alpha: 0.78)
        layer.cornerRadius = 19
        layer.borderColor = UIColor.white.withAlphaComponent(0.20).cgColor
        layer.borderWidth = 1
        slider.minimumValue = 0
        slider.maximumValue = 1
        slider.value = 0.5
        slider.isContinuous = true
        slider.minimumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        slider.maximumTrackTintColor = slider.minimumTrackTintColor
        slider.thumbTintColor = UIColor.white.withAlphaComponent(0.94)
        slider.semanticContentAttribute = .forceLeftToRight
        slider.transform = CGAffineTransform(rotationAngle: .pi / 2)
        slider.addTarget(self, action: #selector(beginDrag), for: .touchDown)
        slider.addTarget(self, action: #selector(valueChanged), for: .valueChanged)
        slider.addTarget(self, action: #selector(endDrag), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        addSubview(slider)

        modeButton.titleLabel?.font = .systemFont(ofSize: 10, weight: .semibold)
        modeButton.tintColor = .white
        modeButton.addTarget(self, action: #selector(toggleMode), for: .touchUpInside)
        addSubview(modeButton)
        displayMode()
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let header: CGFloat = modeButton.isHidden ? 0 : 44
        modeButton.frame = CGRect(x: 0, y: 0, width: bounds.width, height: header)
        let height = max(28, bounds.height - header - 12)
        slider.bounds = CGRect(x: 0, y: 0, width: height, height: bounds.width)
        slider.center = CGPoint(x: bounds.midX, y: header + 6 + height / 2)
    }

    func update(visible: Bool, viewportPosition: CGFloat?) {
        if !visible {
            if !isHidden {
                endDrag()
                isHidden = true
                mode = .computer
                self.viewportPosition = nil
                displayMode()
            }
            return
        }

        isHidden = false
        let hadPan = self.viewportPosition != nil
        self.viewportPosition = viewportPosition
        if hadPan != (viewportPosition != nil) {
            if viewportPosition == nil && mode == .viewport {
                endDrag()
                mode = .computer
            }
            displayMode()
        }
        if mode == .viewport, !dragging, let viewportPosition {
            slider.value = Float(viewportPosition)
        }
    }

    @objc private func toggleMode() {
        guard viewportPosition != nil else { return }
        endDrag()
        mode = mode == .computer ? .viewport : .computer
        displayMode()
    }

    private func displayMode() {
        modeButton.isHidden = viewportPosition == nil
        modeButton.setTitle(mode == .computer ? "电脑" : "画面", for: .normal)
        modeButton.accessibilityLabel = mode == .computer ? "当前滚动电脑，切换为移动画面" : "当前移动画面，切换为滚动电脑"
        slider.accessibilityLabel = mode == .computer ? "电脑滚动条" : "画面滚动条"
        slider.value = mode == .computer ? 0.5 : Float(viewportPosition ?? 0)
        lastValue = slider.value
        setNeedsLayout()
    }

    @objc private func beginDrag() {
        dragging = true
        lastValue = slider.value
    }

    @objc private func valueChanged() {
        let delta = CGFloat(slider.value - lastValue)
        lastValue = slider.value
        if mode == .viewport {
            onViewportPosition?(CGFloat(slider.value))
        } else if delta != 0 {
            onWheel?(delta, !wheelActive)
            wheelActive = true
            if !dragging { endDrag() }
        }
    }

    @objc private func endDrag() {
        dragging = false
        if wheelActive {
            wheelActive = false
            onWheelEnd?()
        }
        if mode == .computer { slider.setValue(0.5, animated: true) }
        lastValue = slider.value
    }
}
