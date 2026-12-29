import AppKit
import ApplicationServices
import ScreenCaptureKit

/// Captures everything in a scrolling window (such as a web page), including what's off the screen:
/// scrolls to the top, then takes a picture, scrolls down, and repeats until the bottom.
@MainActor
final class PageCapture {
    private let windowID: CGWindowID
    /// Where to scroll, in screen points measured from the top-left of the main display.
    private var anchor: CGPoint
    private var stopped = false
    private(set) var scale: CGFloat = 2

    init(windowID: CGWindowID, anchor: CGPoint) {
        self.windowID = windowID
        self.anchor = anchor
    }

    /// Ends early; `capture()` returns what it has so far.
    func stop() { stopped = true }

    func capture() async -> CGImage? {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        scale = CGFloat(filter.pointPixelScale)
        let config = SCStreamConfiguration()
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        config.width = max(Int((window.frame.width * scale).rounded()), 1)
        config.height = max(Int((window.frame.height * scale).rounded()), 1)

        // Just the page, without the browser's own toolbar, when the app says where the page is.
        let area = Self.pageArea(at: anchor, pid: window.owningApplication?.processID, in: window.frame) ?? window.frame
        let crop = CGRect(x: (area.minX - window.frame.minX) * scale, y: (area.minY - window.frame.minY) * scale,
                          width: area.width * scale, height: area.height * scale).integral
        func shoot() async -> CGImage? {
            guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else { return nil }
            return image.cropping(to: crop)
        }
        /// Waits until the page stops changing (scrolling, loading pictures, the scroll bar fading), up to a limit.
        func settled(after pause: Double) async -> CGImage? {
            try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            guard var image = await shoot() else { return nil }
            let deadline = Date().addingTimeInterval(1.6)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let next = await shoot() else { return image }
                if await PageStitcher.same(image, next) { return next }
                image = next
            }
            return image
        }

        // Keep the pointer in the upper part of the page: rows are added from the lower part, so anything
        // that lights up under the pointer stays out of the picture.
        let pointer = CGEvent(source: nil)?.location
        anchor.y = min(anchor.y, area.minY + area.height * 0.3)
        defer { if let pointer { CGWarpMouseCursorPosition(pointer) } }

        guard var first = await shoot() else { return nil }
        for _ in 0..<12 where !stopped {
            scroll(by: 30_000)
            guard let next = await settled(after: 0.2) else { return nil }
            let atTop = await PageStitcher.same(first, next)
            first = next
            if atTop { break }
        }

        let stitcher = PageStitcher()
        guard await stitcher.begin(first) else { return first }
        // Short enough that neither a header nor a footer that stays put can end up in the added part.
        let step = (area.height * 0.55).rounded(.down)
        while !stopped {
            scroll(by: -step)
            guard let image = await settled(after: 0.15) else { break }
            var result = await stitcher.add(image, expected: Int(step * scale))
            if case .stopped = result, !stopped {
                // Perhaps it was slow to move.
                guard let late = await settled(after: 0.6) else { break }
                result = await stitcher.add(late, expected: Int(step * scale))
                if case .stopped = result, !stopped {
                    // Or the page loads more when it reaches the bottom: try once more.
                    scroll(by: -step)
                    guard let more = await settled(after: 0.4) else { break }
                    result = await stitcher.add(more, expected: Int(step * scale))
                }
            }
            guard case .moved = result else { break }
        }
        return await stitcher.finish()
    }

    /// Scrolls whatever is under the anchor. Positive is up, in points.
    private func scroll(by points: CGFloat) {
        // Scrolling goes to the window under the pointer, so put it back if it was moved away.
        if let here = CGEvent(source: nil)?.location, abs(here.x - anchor.x) > 1 || abs(here.y - anchor.y) > 1 {
            CGWarpMouseCursorPosition(anchor)
        }
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                  wheel1: Int32(points), wheel2: 0, wheel3: 0) else { return }
        event.location = anchor
        event.flags = [] // a held key (such as the shortcut's Option) would change what scrolling does
        event.post(tap: .cghidEventTap)
    }

    // MARK: Finding the page

    /// The visible part of the web page (or other scrolling area) at a point, in the same coordinates.
    private static func pageArea(at point: CGPoint, pid: pid_t?, in window: CGRect) -> CGRect? {
        guard let pid else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &found) == .success else { return nil }

        // From the item under the pointer up to its window.
        var chain: [(role: String, frame: CGRect)] = []
        var element = found
        while let current = element, chain.count < 200 {
            let role = value(current, kAXRoleAttribute) as? String ?? ""
            if role == kAXWindowRole { break }
            chain.append((role, frame(of: current) ?? .null))
            element = value(current, kAXParentAttribute).flatMap {
                CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
            }
        }
        // The outermost web page (not a frame inside it), or else the nearest scrolling area.
        guard let start = chain.lastIndex(where: { $0.role == "AXWebArea" })
                ?? chain.firstIndex(where: { $0.role == kAXScrollAreaRole }) else { return nil }
        // A page can report its full height, so trim it to the scrolling area and views that hold it.
        var area = window
        for item in chain[start...] where !item.frame.isNull && item.frame.contains(point) {
            area = area.intersection(item.frame)
        }
        return area.width >= 100 && area.height >= 100 ? area : nil
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let p = value(element, kAXPositionAttribute), let s = value(element, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
