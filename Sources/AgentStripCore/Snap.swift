import CoreGraphics

public enum StripEdge: String, Codable, Sendable {
    case left, right, top, bottom
    public var isVertical: Bool { self == .left || self == .right }
}

/// Where a dropped strip should settle. Coordinates are AppKit's (origin bottom-left).
public enum Snap {
    /// Picks the screen edge nearest to `center` and the strip's 0...1 position along it
    /// (0 = top for vertical edges, 0 = left for horizontal ones).
    public static func settle(center: CGPoint, area: CGRect, size: (StripEdge) -> CGSize) -> (edge: StripEdge, along: Double) {
        let distances: [(StripEdge, CGFloat)] = [
            (.left, center.x - area.minX), (.right, area.maxX - center.x),
            (.bottom, center.y - area.minY), (.top, area.maxY - center.y),
        ]
        let edge = distances.min { $0.1 < $1.1 }!.0
        let s = size(edge)
        let along: Double
        if edge.isVertical {
            let travel = max(1, area.height - s.height)
            along = 1 - Double((center.y - s.height / 2 - area.minY) / travel)
        } else {
            let travel = max(1, area.width - s.width)
            along = Double((center.x - s.width / 2 - area.minX) / travel)
        }
        return (edge, min(1, max(0, along)))
    }
}
