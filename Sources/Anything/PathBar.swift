import AppKit

/// The strip along the bottom of a window that says where the thing on show is: each folder
/// above it, and each archive it is inside, as a name that can be clicked to go there.
final class PathBar: NSView {
    struct Step: Equatable {
        let name: String
        let isFile: Bool
    }

    static let height: CGFloat = 24
    /// Called with the index of the step that was clicked.
    var onChoose: ((Int) -> Void)?
    var steps: [Step] = [] { didSet { if steps != oldValue { needsDisplay = true } } }
    private var frames: [(index: Int, rect: NSRect)] = []
    private var hovered: Int?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    private static let font = NSFont.systemFont(ofSize: 11.5)

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
        frames = []
        guard !steps.isEmpty else { return }
        let gap: CGFloat = 18, inset: CGFloat = 12
        func width(_ step: Step) -> CGFloat { ceil((step.name as NSString).size(withAttributes: [.font: Self.font]).width) }
        // As many of the last steps as fit: where one is matters more the nearer it is.
        var first = steps.count - 1, used = width(steps[first])
        while first > 0, used + gap + width(steps[first - 1]) < bounds.width - inset * 2 - 24 {
            first -= 1
            used += gap + width(steps[first])
        }
        var x = inset
        if first > 0 {
            ("…" as NSString).draw(at: NSPoint(x: x, y: 5), withAttributes: [.font: Self.font, .foregroundColor: NSColor.tertiaryLabelColor])
            x += 16
        }
        for index in first..<steps.count {
            let step = steps[index], last = index == steps.count - 1
            if index > first {
                ("›" as NSString).draw(at: NSPoint(x: x - gap + 6, y: 4), withAttributes: [.font: Self.font, .foregroundColor: NSColor.tertiaryLabelColor])
            }
            let wide = width(step)
            let rect = NSRect(x: x - 4, y: 3, width: wide + 8, height: bounds.height - 6)
            if hovered == index, !last {
                NSColor.labelColor.withAlphaComponent(0.08).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            }
            (step.name as NSString).draw(at: NSPoint(x: x, y: 5), withAttributes: [
                .font: Self.font, .foregroundColor: last ? NSColor.labelColor : NSColor.secondaryLabelColor,
            ])
            frames.append((index, rect))
            x += wide + gap
        }
    }

    private func step(at point: NSPoint) -> Int? { frames.first { $0.rect.contains(point) }?.index }

    override func mouseMoved(with event: NSEvent) {
        let now = step(at: convert(event.locationInWindow, from: nil))
        if now != hovered { hovered = now; needsDisplay = true }
    }

    override func mouseExited(with event: NSEvent) {
        if hovered != nil { hovered = nil; needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        guard let index = step(at: convert(event.locationInWindow, from: nil)), index < steps.count - 1 else { return }
        onChoose?(index)
    }

    // Read as a list of the places above this one.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { "Path" }
    override func accessibilityValue() -> Any? { steps.map(\.name).joined(separator: ", then ") }
}
