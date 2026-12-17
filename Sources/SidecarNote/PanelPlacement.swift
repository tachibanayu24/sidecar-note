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

    var display: String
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

    init(display: String, width: CGFloat, height: CGFloat, anchorsRight: Bool, sideMargin: CGFloat, topMargin: CGFloat) {
        self.display = display
        self.width = width
        self.height = height
        self.anchorsRight = anchorsRight
        self.sideMargin = sideMargin
        self.topMargin = topMargin
    }

    /// The placement that reproduces `frame` on a display whose visible area is `area`.
    init(frame: NSRect, in area: NSRect, display: String) {
        let right = frame.midX >= area.midX
        self.init(display: display, width: frame.width, height: frame.height, anchorsRight: right,
                  sideMargin: right ? area.maxX - frame.maxX : frame.minX - area.minX,
                  topMargin: area.maxY - frame.maxY)
    }

    /// First launch: at the right edge, vertically centered.
    static func initial(in area: NSRect, display: String) -> PanelPlacement {
        PanelPlacement(display: display, width: defaultSize.width, height: defaultSize.height, anchorsRight: true,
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

/// Remembers the panel's placement for every arrangement of displays it has been used with, so docking to a
/// big screen and going back to the built-in one each bring back their own position and size.
struct PanelPlacementStore {
    struct Saved: Codable, Equatable {
        var configs: [String: PanelPlacement] = [:]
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

    func save(_ placement: PanelPlacement, displays: [DisplayInfo]) {
        var s = saved
        s.configs[PanelPlacementStore.configKey(displays)] = placement
        s.last = placement
        saved = s
    }

    /// Identifies an arrangement: which displays, at which size and position.
    static func configKey(_ displays: [DisplayInfo]) -> String {
        displays.map { d in
            "\(d.id)@\(Int(d.frame.minX)),\(Int(d.frame.minY)),\(Int(d.frame.width))x\(Int(d.frame.height))"
        }.sorted().joined(separator: "|")
    }

    /// The placement to use with `displays`: the one saved for this arrangement, else the last one used
    /// anywhere (on its own display if connected, otherwise on `fallback`, the display under the pointer),
    /// else the initial one.
    static func resolve(_ saved: Saved, displays: [DisplayInfo], fallback: DisplayInfo) -> (PanelPlacement, DisplayInfo) {
        if let p = saved.configs[configKey(displays)], let d = displays.first(where: { $0.id == p.display }) {
            return (p, d)
        }
        if var p = saved.last {
            let d = displays.first { $0.id == p.display } ?? fallback
            p.display = d.id
            return (p, d)
        }
        return (.initial(in: fallback.visibleFrame, display: fallback.id), fallback)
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
