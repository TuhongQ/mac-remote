import CoreGraphics
import Foundation

enum TrackpadAction: Equatable {
    case click(CGPoint, right: Bool)
    case move(CGPoint, at: CGPoint, elapsed: TimeInterval)
    case press(CGPoint)
    case release
    case scroll(CGPoint, at: CGPoint, starting: Bool)
    case endScroll
    case pinch(CGFloat, from: CGPoint, to: CGPoint, remoteZoomSteps: Int)
    case key(String)
    case mission
    case reveal
}

struct TrackpadGesture<Finger: Hashable> {
    private enum Mode { case pending, pointer, scroll, drag, zoom, swipe, ignored }

    private var points: [Finger: CGPoint] = [:]
    private var origins: [Finger: CGPoint] = [:]
    private var mode = Mode.pending
    private var anchor = CGPoint.zero
    private var lastCenter = CGPoint.zero
    private var initialSpacing: CGFloat = 0
    private var previousSpacing: CGFloat = 0
    private var zoomTravel: CGFloat = 0
    private var beganAt: TimeInterval = 0
    private var updatedAt: TimeInterval = 0
    private var movedTooFarForTap = false
    private var revealOnHold = false
    private var threeFingerDrag = true

    var holdDelay: TimeInterval? {
        guard mode == .pending, points.count == 1 else { return nil }
        return revealOnHold ? 0.9 : 0.45
    }

    mutating func begin(_ fingers: [Finger: CGPoint], at time: TimeInterval,
                        threeFingerDrag: Bool, revealOnHold: Bool) -> [TrackpadAction] {
        let wasEmpty = points.isEmpty
        points.merge(fingers) { _, new in new }
        guard mode != .ignored else { return [] }
        let actions = releaseActions()
        if wasEmpty { beganAt = time; movedTooFarForTap = false }
        if mode != .pending { movedTooFarForTap = true }
        mode = .pending
        origins = points
        anchor = Self.centroid(points)
        lastCenter = anchor
        initialSpacing = spacing
        previousSpacing = initialSpacing
        zoomTravel = 0
        updatedAt = time
        self.threeFingerDrag = threeFingerDrag
        self.revealOnHold = wasEmpty && revealOnHold
        return actions
    }

    mutating func move(_ fingers: [Finger: CGPoint], at time: TimeInterval) -> [TrackpadAction] {
        guard mode != .ignored, !points.isEmpty else { return [] }
        for (id, point) in fingers where points[id] != nil { points[id] = point }
        let center = Self.centroid(points)
        let previousCenter = lastCenter
        let delta = Self.subtract(center, previousCenter)
        let fromStart = Self.subtract(center, anchor)
        let elapsed = min(max(time - updatedAt, 0.008), 0.1)
        updatedAt = time
        lastCenter = center

        if mode == .pending {
            let displacement = points.map { id, point in Self.subtract(point, origins[id] ?? point) }
            let largestMove = displacement.map(Self.length).max() ?? 0
            if largestMove >= 10 { movedTooFarForTap = true }
            switch points.count {
            case 1 where largestMove >= 4:
                mode = .pointer
                return [.move(fromStart, at: center, elapsed: elapsed)]
            case 2 where largestMove >= 8:
                let change = spacing - initialSpacing
                let pan = Self.length(fromStart)
                let a = displacement[0], b = displacement[1]
                let lengths = Self.length(a) * Self.length(b)
                let direction = lengths > 9 ? (a.x * b.x + a.y * b.y) / lengths : 0
                if (direction < -0.3 && abs(change) >= 10) ||
                    (direction < 0.5 && abs(change) > 18 && abs(change) > 1.7 * pan) {
                    mode = .zoom
                    previousSpacing = spacing
                    return pinch(from: initialSpacing, to: previousSpacing, previous: anchor, center: center)
                }
                guard pan >= 6, abs(change) < max(8, pan) || direction > 0.3 || pan >= 15 else { return [] }
                mode = .scroll
                return [.scroll(fromStart, at: anchor, starting: true)]
            case 3 where largestMove >= 5 && threeFingerDrag:
                mode = .drag
                return [.press(anchor), .move(fromStart, at: center, elapsed: elapsed)]
            case 4 where largestMove >= 8:
                mode = .swipe
            default: break
            }
            return []
        }

        switch mode {
        case .pointer, .drag:
            return [.move(delta, at: center, elapsed: elapsed)]
        case .scroll:
            return [.scroll(delta, at: center, starting: false)]
        case .zoom:
            let distance = spacing
            let before = previousSpacing
            previousSpacing = distance
            return pinch(from: before, to: distance, previous: previousCenter, center: center)
        default:
            return []
        }
    }

    mutating func hold() -> [TrackpadAction] {
        guard holdDelay != nil, !movedTooFarForTap else { return [] }
        if revealOnHold {
            mode = .ignored
            return [.reveal]
        }
        mode = .drag
        return [.press(anchor)]
    }

    mutating func end(_ ids: [Finger], at time: TimeInterval) -> [TrackpadAction] {
        guard !points.isEmpty else { return [] }
        var actions = releaseActions()
        if mode == .pending, !movedTooFarForTap, time - beganAt <= 0.32 {
            if points.count == 1 { actions = [.click(lastCenter, right: false)] }
            if points.count == 2 { actions = [.click(lastCenter, right: true)] }
        } else if mode == .swipe {
            let delta = Self.subtract(lastCenter, anchor)
            if abs(delta.x) > abs(delta.y), abs(delta.x) >= 50 {
                actions = [.key(delta.x < 0 ? "ctrl+right" : "ctrl+left")]
            } else if delta.y <= -50 {
                actions = [.mission]
            } else if delta.y >= 50 {
                actions = [.key("ctrl+down")]
            }
        }
        for id in ids { points.removeValue(forKey: id) }
        mode = points.isEmpty ? .pending : .ignored
        return actions
    }

    mutating func cancel() -> [TrackpadAction] {
        let actions = releaseActions()
        self = Self()
        return actions
    }

    private func releaseActions() -> [TrackpadAction] {
        switch mode {
        case .drag: return [.release]
        case .scroll: return [.endScroll]
        default: return []
        }
    }

    private mutating func pinch(from before: CGFloat, to after: CGFloat,
                                previous: CGPoint, center: CGPoint) -> [TrackpadAction] {
        zoomTravel += after - before
        let steps = Int(zoomTravel / 36)
        zoomTravel -= CGFloat(steps) * 36
        return [.pinch(max(after, 1) / max(before, 1), from: previous, to: center, remoteZoomSteps: steps)]
    }

    private var spacing: CGFloat {
        let two = Array(points.values)
        guard two.count == 2 else { return 0 }
        return Self.length(Self.subtract(two[0], two[1]))
    }

    private static func centroid(_ fingers: [Finger: CGPoint]) -> CGPoint {
        let sum = fingers.values.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let count = CGFloat(max(fingers.count, 1))
        return CGPoint(x: sum.x / count, y: sum.y / count)
    }

    private static func subtract(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: a.x - b.x, y: a.y - b.y)
    }

    private static func length(_ point: CGPoint) -> CGFloat { hypot(point.x, point.y) }
}
