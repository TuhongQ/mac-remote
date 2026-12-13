import CoreGraphics
import Foundation

struct CursorTracker {
    private struct Move {
        let sequence: Int
        let delta: CGPoint
    }

    private(set) var displaySize = CGSize.zero
    private var base: CGPoint?
    private var absoluteUntil: TimeInterval = 0
    private var pending: [Move] = []

    var position: CGPoint? {
        guard let base, (0...1).contains(base.x), (0...1).contains(base.y) else { return nil }
        guard displaySize.width > 0, displaySize.height > 0 else { return base }
        let offset = pending.reduce(CGPoint.zero) {
            CGPoint(x: $0.x + $1.delta.x, y: $0.y + $1.delta.y)
        }
        return CGPoint(x: min(max(base.x + offset.x / displaySize.width, 0), 1),
                       y: min(max(base.y + offset.y / displaySize.height, 0), 1))
    }

    mutating func setDisplaySize(_ size: CGSize) {
        guard size != displaySize, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return }
        displaySize = size
        pending.removeAll(keepingCapacity: true)
    }

    mutating func report(_ point: CGPoint, through sequence: Int, now: TimeInterval) {
        guard point.x.isFinite, point.y.isFinite else { return }
        pending.removeAll { $0.sequence <= sequence }
        // Keep the immediate position of a tap briefly while older positions are in flight.
        if now >= absoluteUntil { base = point }
    }

    mutating func hide() {
        base = nil
        absoluteUntil = 0
        pending.removeAll(keepingCapacity: true)
    }

    mutating func move(by delta: CGPoint, sequence: Int) {
        guard base != nil, displaySize.width > 0, displaySize.height > 0 else { return }
        pending.append(Move(sequence: sequence, delta: delta))
        if pending.count > 180 { pending.removeFirst(pending.count - 180) }
    }

    mutating func place(at point: CGPoint, now: TimeInterval) {
        guard base != nil else { return }
        base = point
        absoluteUntil = now + 0.25
        pending.removeAll(keepingCapacity: true)
    }
}
