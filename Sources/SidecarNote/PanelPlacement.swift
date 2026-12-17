import AppKit

/// One connected display, reduced to what placing the panel needs (so the geometry below is plain arithmetic).
struct DisplayInfo: Equatable {
    let id: String
    let frame: NSRect
    let visibleFrame: NSRect
}

/// Where the panel sits on a display. Stored relative to the display's visible area — anchored to the nearer
/// side edge and to the top — so it stays put when the resolution, the Dock or the menu bar change.
struct PanelPlacement: Codable, Equatable {
    enum Side { case left, right }

    var width: CGFloat
    var height: CGFloat
    var anchorsRight: Bool
    var sideMargin: CGFloat
    var topMargin: CGFloat

    static let defaultSize = NSSize(width: 440, height: 580)
    static let minSize = NSSize(width: 300, height: 220)
    /// Gap kept to a screen edge the panel is snapped to.
    static let edgeMargin: CGFloat = 8
    private static let snapDistance: CGFloat = 12

    init(width: CGFloat, height: CGFloat, anchorsRight: Bool, sideMargin: CGFloat, topMargin: CGFloat) {
        self.width = width
        self.height = height
        self.anchorsRight = anchorsRight
        self.sideMargin = sideMargin
        self.topMargin = topMargin
    }

    /// The placement that reproduces `frame` on a display whose visible area is `area`.
    init(frame: NSRect, in area: NSRect) {
        let right = frame.midX >= area.midX
        self.init(width: frame.width, height: frame.height, anchorsRight: right,
                  sideMargin: right ? area.maxX - frame.maxX : frame.minX - area.minX,
                  topMargin: area.maxY - frame.maxY)
    }

    /// First launch: at the right edge, vertically centered.
    static func initial(in area: NSRect) -> PanelPlacement {
        PanelPlacement(width: defaultSize.width, height: defaultSize.height, anchorsRight: true,
                       sideMargin: 16, topMargin: max(16, (area.height - defaultSize.height) / 2))
    }

    /// The panel's frame in a visible area, shrunk and moved as needed to lie fully inside it.
    func frame(in area: NSRect) -> NSRect {
        let w = min(max(width, PanelPlacement.minSize.width), area.width)
        let h = min(max(height, PanelPlacement.minSize.height), area.height)
        let wanted = anchorsRight ? area.maxX - sideMargin - w : area.minX + sideMargin
        let x = min(max(wanted, area.minX), area.maxX - w)
        let y = min(max(area.maxY - topMargin - h, area.minY), area.maxY - h)
        return NSRect(x: round(x), y: round(y), width: round(w), height: round(h))
    }

    // MARK: Dragging

    /// Where a drag may put `frame` on a display with the visible area `area`: snapped to the edges it has come
    /// close to (unless `snapping` is off), and never with its top — the strip it is dragged by — above the
    /// area, where the menu bar would cover it.
    static func dragged(_ frame: NSRect, in area: NSRect, snapping: Bool) -> NSRect {
        var f = snapping ? snapped(frame, in: area) : frame
        f.origin.y = min(f.origin.y, area.maxY - f.height)
        return f
    }

    /// `frame` pulled onto the edges of `area` it has come close to.
    static func snapped(_ frame: NSRect, in area: NSRect) -> NSRect {
        func snap(_ value: CGFloat, to lines: [CGFloat]) -> CGFloat {
            let nearest = lines.min { abs($0 - value) < abs($1 - value) } ?? value
            return abs(nearest - value) <= snapDistance ? nearest : value
        }
        var f = frame
        f.origin.x = snap(frame.minX, to: [area.minX + edgeMargin, area.maxX - edgeMargin - frame.width])
        f.origin.y = snap(frame.minY, to: [area.minY + edgeMargin, area.maxY - edgeMargin - frame.height])
        return f
    }

    // MARK: Sliding in and out

    /// The side the panel slides out to: the screen edge it sits closer to.
    static func hideSide(for frame: NSRect, on screen: NSRect) -> Side {
        frame.midX < screen.midX ? .left : .right
    }

    /// Where the panel slides from / to. Normally just past its screen's edge; when another display sits on
    /// that side, a short slide (with the fade) keeps the animation from spilling onto that display.
    static func offscreenFrame(for frame: NSRect, on screen: NSRect, others: [NSRect]) -> NSRect {
        let side = hideSide(for: frame, on: screen)
        var f = frame
        f.origin.x = side == .right ? screen.maxX + 24 : screen.minX - frame.width - 24
        if others.contains(where: { $0.intersects(f.union(frame)) }) {
            f.origin.x = frame.minX + (side == .right ? 36 : -36)
        }
        return f
    }
}

/// Remembers the panel's placement for every display it has been used on, so the built-in screen and a big
/// external one each bring back their own position and size.
struct PanelPlacementStore {
    struct Saved: Codable, Equatable {
        var displays: [String: PanelPlacement] = [:]
        var last: PanelPlacement?
    }

    private let defaults: UserDefaults
    private static let key = "panelPlacements"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var saved: Saved {
        get {
            guard let data = defaults.data(forKey: PanelPlacementStore.key) else { return Saved() }
            return (try? JSONDecoder().decode(Saved.self, from: data)) ?? Saved()
        }
        nonmutating set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: PanelPlacementStore.key)
        }
    }

    func save(_ placement: PanelPlacement, on display: DisplayInfo) {
        var s = saved
        s.displays[PanelPlacementStore.displayKey(display)] = placement
        // Also under the bare id: what this display falls back to at a resolution it hasn't been used at.
        s.displays[display.id] = placement
        s.last = placement
        saved = s
    }

    /// Makes `placement` the display's own if it has none yet, so that a display the panel was never moved on
    /// keeps showing it in the same place instead of following what is done on other displays.
    func adopt(_ placement: PanelPlacement, on display: DisplayInfo) {
        var s = saved
        guard s.displays[PanelPlacementStore.displayKey(display)] == nil, s.displays[display.id] == nil else { return }
        s.displays[PanelPlacementStore.displayKey(display)] = placement
        s.displays[display.id] = placement
        saved = s
    }

    /// A display at one resolution: the same screen scaled differently gets a placement of its own.
    static func displayKey(_ display: DisplayInfo) -> String {
        "\(display.id)@\(Int(display.frame.width))x\(Int(display.frame.height))"
    }

    /// Identifies an arrangement of displays: which ones, at which size and position.
    static func arrangementKey(_ displays: [DisplayInfo]) -> String {
        displays.map { "\(displayKey($0))@\(Int($0.frame.minX)),\(Int($0.frame.minY))" }.sorted().joined(separator: "|")
    }

    /// The placement to use on `display`: its own at this resolution, else its latest at any resolution, else
    /// the one saved last on any display, else the initial one.
    static func resolve(_ saved: Saved, on display: DisplayInfo) -> PanelPlacement {
        saved.displays[displayKey(display)] ?? saved.displays[display.id] ?? saved.last
            ?? .initial(in: display.visibleFrame)
    }
}

extension NSScreen {
    /// Stable across reconnects and restarts, unlike the display number.
    var displayUUID: String {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() else {
            return localizedName
        }
        return CFUUIDCreateString(nil, uuid) as String
    }

    var displayInfo: DisplayInfo {
        DisplayInfo(id: displayUUID, frame: frame, visibleFrame: visibleFrame)
    }
}
