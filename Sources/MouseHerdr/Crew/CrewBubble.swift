import Foundation

/// Where the bubble of a Kiro Crew chat goes. Its command and its buttons have to be seen whole, so
/// it is drawn over the wheel, and what it covers can't be pointed at through it.
///
/// Everything here is measured from the wheel's centre, with y going down.
enum CrewBubble {
    /// How far the bubble stays off a hub that the pointer is on.
    static let gap: CGFloat = 6
    /// How far beside the way to a bubble the pointer may be and still be on it.
    static let slack: CGFloat = 16

    static func rect(at spot: CGPoint, _ size: CGSize) -> CGRect {
        CGRect(x: spot.x - size.width / 2, y: spot.y - size.height / 2, width: size.width, height: size.height)
    }

    /// The point of `rect` that is nearest to the wheel's centre.
    private static func nearest(_ rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(0, rect.minX), rect.maxX), y: min(max(0, rect.minY), rect.maxY))
    }

    static func covers(hub: CGFloat, _ rect: CGRect) -> Bool { hypot(nearest(rect).x, nearest(rect).y) < hub }

    /// Whether `point` is on the way from `start` to anywhere on the bubble: on a line between them,
    /// or close to one.
    static func isOnWay(from start: CGPoint, to rect: CGRect, _ point: CGPoint) -> Bool {
        for step in 0...64 {
            // The bubble as seen part of the way there: smaller, and nearer to the start.
            let t = CGFloat(step) / 64
            let left: CGFloat = start.x + (rect.minX - start.x) * t, right: CGFloat = start.x + (rect.maxX - start.x) * t
            let top: CGFloat = start.y + (rect.minY - start.y) * t, bottom: CGFloat = start.y + (rect.maxY - start.y) * t
            let x = max(left - point.x, point.x - right, 0), y = max(top - point.y, point.y - bottom, 0)
            if hypot(x, y) <= slack { return true }
        }
        return false
    }

    /// The nearest place to `spot`, inside `room`, where the bubble leaves the hub free. Near the
    /// edge of a screen it would otherwise come up under a pointer that rests on the hub.
    static func offHub(_ spot: CGPoint, _ size: CGSize, hub: CGFloat, room: CGRect?) -> CGPoint {
        let rect = rect(at: spot, size), clear = hub + gap
        guard covers(hub: clear, rect) else { return spot }
        // Straight to a side, up or down, until its edge or corner is just clear of the hub.
        let near = nearest(rect)
        let x = (clear * clear - near.y * near.y).squareRoot() + size.width / 2
        let y = (clear * clear - near.x * near.x).squareRoot() + size.height / 2
        let spots = [CGPoint(x: x, y: spot.y), CGPoint(x: -x, y: spot.y), CGPoint(x: spot.x, y: y), CGPoint(x: spot.x, y: -y)]
        func distance(_ p: CGPoint) -> CGFloat { hypot(p.x - spot.x, p.y - spot.y) }
        let seen = spots.filter { p in room?.contains(Self.rect(at: p, size)) ?? true }
        return seen.min { distance($0) < distance($1) } ?? spot
    }
}
