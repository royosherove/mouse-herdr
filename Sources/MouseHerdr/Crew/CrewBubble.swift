import Foundation

/// Where the bubble of a Kiro Crew chat goes. Its command and its buttons have to be seen whole, so
/// it is drawn over the wheel, and what it covers can't be pointed at through it.
///
/// Everything here is measured from the wheel's centre, with y going down.
enum CrewBubble {
    /// How far the bubble stays off a hub that the pointer is on.
    static let gap: CGFloat = 6
    /// This close to the bubble, passing over another wedge does not change what is aimed at.
    static let beside: CGFloat = 8

    static func rect(at spot: CGPoint, _ size: CGSize) -> CGRect {
        CGRect(x: spot.x - size.width / 2, y: spot.y - size.height / 2, width: size.width, height: size.height)
    }

    /// The point of `rect` that is nearest to the wheel's centre.
    private static func nearest(_ rect: CGRect) -> CGPoint {
        CGPoint(x: min(max(0, rect.minX), rect.maxX), y: min(max(0, rect.minY), rect.maxY))
    }

    static func covers(hub: CGFloat, _ rect: CGRect) -> Bool { hypot(nearest(rect).x, nearest(rect).y) < hub }

    /// Whether `point` is on the way from the hub to the bubble: in the shape that a string around
    /// both of them would have.
    static func isBetween(hub: CGFloat, _ rect: CGRect, _ point: CGPoint) -> Bool {
        for step in 0...64 {
            let t = CGFloat(step) / 64
            // The hub shrunk by as much as the bubble has grown, and moved as far towards it.
            let left: CGFloat = rect.minX * t - point.x, right: CGFloat = point.x - rect.maxX * t
            let above: CGFloat = rect.minY * t - point.y, below: CGFloat = point.y - rect.maxY * t
            if hypot(max(left, right, 0), max(above, below, 0)) <= hub * (1 - t) + 1 { return true }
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
