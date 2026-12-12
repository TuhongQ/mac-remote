import CoreGraphics

struct ScreenViewport {
    private(set) var scale: CGFloat = 1
    private var offset = CGPoint.zero

    var isMagnified: Bool { scale > 1 }

    static func aspectFit(_ pixels: CGSize, in bounds: CGRect) -> CGRect? {
        guard pixels.width > 0, pixels.height > 0, bounds.width > 0, bounds.height > 0 else { return nil }
        let scale = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let size = CGSize(width: pixels.width * scale, height: pixels.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    func frame(for artwork: CGRect) -> CGRect {
        CGRect(x: artwork.minX + offset.x, y: artwork.minY + offset.y,
               width: artwork.width * scale, height: artwork.height * scale)
    }

    mutating func pinch(by multiplier: CGFloat, from previous: CGPoint, to current: CGPoint,
                       artwork: CGRect, bounds: CGRect) {
        guard multiplier.isFinite, multiplier > 0 else { return }
        let nextScale = min(max(scale * multiplier, 1), 5)
        guard nextScale > 1 else { self = Self(); return }
        let origin = frame(for: artwork).origin
        let factor = nextScale / scale
        offset = CGPoint(x: current.x - (previous.x - origin.x) * factor - artwork.minX,
                         y: current.y - (previous.y - origin.y) * factor - artwork.minY)
        scale = nextScale
        constrain(artwork: artwork, bounds: bounds)
    }

    mutating func pan(by delta: CGPoint, artwork: CGRect, bounds: CGRect) {
        guard isMagnified else { return }
        offset.x += delta.x
        offset.y += delta.y
        constrain(artwork: artwork, bounds: bounds)
    }

    mutating func constrain(artwork: CGRect, bounds: CGRect) {
        let rendered = frame(for: artwork)
        func boundedOrigin(_ origin: CGFloat, size: CGFloat, low: CGFloat, high: CGFloat) -> CGFloat {
            if size <= high - low { return (low + high - size) / 2 }
            return min(max(origin, high - size), low)
        }
        offset.x = boundedOrigin(rendered.minX, size: rendered.width, low: bounds.minX, high: bounds.maxX) - artwork.minX
        offset.y = boundedOrigin(rendered.minY, size: rendered.height, low: bounds.minY, high: bounds.maxY) - artwork.minY
    }

    func verticalProgress(artwork: CGRect, bounds: CGRect) -> CGFloat? {
        let rendered = frame(for: artwork)
        let travel = rendered.height - bounds.height
        guard travel > 1 else { return nil }
        return min(max((bounds.minY - rendered.minY) / travel, 0), 1)
    }

    mutating func setVerticalProgress(_ progress: CGFloat, artwork: CGRect, bounds: CGRect) {
        let rendered = frame(for: artwork)
        let travel = rendered.height - bounds.height
        guard isMagnified, travel > 1 else { return }
        let desiredTop = bounds.minY - min(max(progress, 0), 1) * travel
        pan(by: CGPoint(x: 0, y: desiredTop - rendered.minY), artwork: artwork, bounds: bounds)
    }

    func normalized(_ point: CGPoint, artwork: CGRect, bounds: CGRect) -> CGPoint? {
        let shown = frame(for: artwork)
        guard bounds.contains(point), shown.contains(point) else { return nil }
        return CGPoint(x: (point.x - shown.minX) / shown.width, y: (point.y - shown.minY) / shown.height)
    }
}
