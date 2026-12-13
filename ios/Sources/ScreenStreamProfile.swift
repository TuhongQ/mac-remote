import CoreGraphics
import Foundation

struct ScreenStreamProfile: Equatable {
    struct Viewport: Equatable {
        let width: Int
        let height: Int
        let pixelWidth: Int
        let pixelHeight: Int

        init?(points: CGSize, nativeScale: CGFloat) {
            guard (120...8192).contains(points.width), (120...8192).contains(points.height),
                  (1...4).contains(nativeScale) else { return nil }
            width = Self.even(points.width)
            height = Self.even(points.height)
            pixelWidth = Self.even(points.width * nativeScale)
            pixelHeight = Self.even(points.height * nativeScale)
        }

        private static func even(_ value: CGFloat) -> Int { Int((value / 2).rounded()) * 2 }
    }

    let video: Bool
    let width: Int
    let height: Int?
    let cursor: Bool
    let fitWidth: Int?
    let fitHeight: Int?

    init(viewport: Viewport?, video: Bool, windows: Bool, localCursor: Bool, adaptMac: Bool, tablet: Bool) {
        self.video = video
        cursor = localCursor
        let maxWidth = video ? (windows ? 2560 : 2880) : 1800
        let fallback = tablet ? (video ? 1920 : 1440) : (video ? 1280 : 1000)

        let preferredWidth = windows ? (viewport?.pixelWidth ?? fallback) : max(viewport?.pixelWidth ?? 0, fallback)
        height = windows ? viewport.map { min($0.pixelHeight, maxWidth) } : nil
        if let viewport, adaptMac && !windows {
            // The remote mirrors a virtual display using these logical dimensions.
            let scale = min(1, 2560 / Double(max(viewport.width, viewport.height)))
            fitWidth = Int(Double(viewport.width) * scale) & ~1
            fitHeight = Int(Double(viewport.height) * scale) & ~1

            // On tall displays, keep the decoded height in the same range as the width limit.
            let heightLimitedWidth = maxWidth * viewport.width / viewport.height
            width = max(320, min(preferredWidth, maxWidth, heightLimitedWidth)) & ~1
        } else {
            fitWidth = nil
            fitHeight = nil
            width = min(preferredWidth, maxWidth) & ~1
        }
    }

    var message: [String: Any] {
        var fields: [String: Any] = ["t": "screen", "on": true, "w": width,
                                     "fps": video ? 30 : 15, "ack": true,
                                     "codec": video ? "h264" : "jpeg", "cursor": cursor]
        if let fitWidth, let fitHeight { fields["fit"] = ["w": fitWidth, "h": fitHeight] }
        if let height { fields["h"] = height }
        return fields
    }

    static let stopMessage: [String: Any] = ["t": "screen", "on": false]
}
