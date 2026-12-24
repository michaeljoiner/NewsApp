import SwiftUI
import AppKit

// Native AppKit controls for Settings choices that should preview themselves.
//
// A SwiftUI menu `Picker` on macOS flattens every row into a plain system-font
// title, so font names can't be drawn in their own face and rows can't carry
// a picture. An `NSPopUpButton` keeps the native look, keyboard handling and
// VoiceOver, and its menu items honor `attributedTitle` (any font), `image`
// and `subtitle`. The segmented control does the same for short either/or
// choices, with a small picture beside each label.

/// How one option draws itself in a preview menu or segmented control.
struct PreviewOption {
    var title: String
    /// Face the title is drawn in. Nil keeps the menu's system font.
    var font: NSFont? = nil
    /// Second line under the title (macOS 14.4 and later).
    var subtitle: String? = nil
    var image: NSImage? = nil
    /// Styled line drawn under the title inside the open menu only. The closed
    /// button keeps showing the one-line title.
    var detail: NSAttributedString? = nil
}

/// Pop-up button whose menu items preview themselves (font, picture, subtitle).
struct PreviewPopUpButton<Value: Hashable>: NSViewRepresentable {
    let accessibilityLabel: String
    @Binding var selection: Value
    let values: [Value]
    /// Change this when something the options draw (not the values) changes,
    /// such as the sizes a preset line reports, so the menu is rebuilt.
    var refreshKey: AnyHashable = 0
    let option: (Value) -> PreviewOption

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))
        button.setAccessibilityLabel(accessibilityLabel)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        rebuildMenu(of: button, coordinator: context.coordinator)
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.selection = $selection
        if context.coordinator.values != values || context.coordinator.refreshKey != refreshKey {
            rebuildMenu(of: button, coordinator: context.coordinator)
        }
        if let index = values.firstIndex(of: selection), button.indexOfSelectedItem != index {
            button.selectItem(at: index)
            showSelectedTitle(in: button, coordinator: context.coordinator)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        let natural = nsView.intrinsicContentSize
        // With detail lines the menu's widest row is the detail, which would
        // stretch the closed button. Size it to the one-line titles instead.
        guard let titles = context.coordinator.closedTitles, !titles.isEmpty else { return natural }
        let widest = titles.map { ceil($0.size().width) }.max() ?? 0
        return CGSize(width: min(natural.width, widest + 40), height: natural.height)
    }

    private func rebuildMenu(of button: NSPopUpButton, coordinator: Coordinator) {
        coordinator.values = values
        coordinator.refreshKey = refreshKey
        button.removeAllItems()
        var closedTitles: [NSAttributedString] = []
        var hasDetail = false
        for value in values {
            let preview = option(value)
            let item = NSMenuItem(title: preview.title, action: nil, keyEquivalent: "")
            let title = NSAttributedString(
                string: preview.title,
                attributes: [.font: preview.font ?? NSFont.menuFont(ofSize: 0)]
            )
            closedTitles.append(title)
            if let detail = preview.detail {
                hasDetail = true
                let full = NSMutableAttributedString(attributedString: title)
                full.append(NSAttributedString(string: "\n"))
                full.append(detail)
                item.attributedTitle = full
            } else if preview.font != nil {
                item.attributedTitle = title
            }
            if let subtitle = preview.subtitle, #available(macOS 14.4, *) {
                item.subtitle = subtitle
            }
            item.image = preview.image
            item.setAccessibilityLabel(preview.title)
            button.menu?.addItem(item)
        }
        coordinator.closedTitles = hasDetail ? closedTitles : nil
        if let index = values.firstIndex(of: selection) {
            button.selectItem(at: index)
        }
        showSelectedTitle(in: button, coordinator: coordinator)
        button.invalidateIntrinsicContentSize()
    }

    /// A pop-up button normally draws its selected menu item. When items carry
    /// a detail line, draw a separate one-line item so the button stays one
    /// line tall.
    private func showSelectedTitle(in button: NSPopUpButton, coordinator: Coordinator) {
        guard let cell = button.cell as? NSPopUpButtonCell else { return }
        guard let titles = coordinator.closedTitles,
              titles.indices.contains(button.indexOfSelectedItem) else {
            cell.usesItemFromMenu = true
            return
        }
        let shown = NSMenuItem(title: titles[button.indexOfSelectedItem].string, action: nil, keyEquivalent: "")
        shown.attributedTitle = titles[button.indexOfSelectedItem]
        cell.usesItemFromMenu = false
        cell.menuItem = shown
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<Value>
        var values: [Value] = []
        var refreshKey: AnyHashable = 0
        /// One-line titles for the closed button, set when items have details.
        var closedTitles: [NSAttributedString]?

        init(selection: Binding<Value>) {
            self.selection = selection
        }

        @objc func choose(_ sender: NSPopUpButton) {
            let index = sender.indexOfSelectedItem
            guard values.indices.contains(index) else { return }
            if let titles = closedTitles, titles.indices.contains(index),
               let cell = sender.cell as? NSPopUpButtonCell {
                let shown = NSMenuItem(title: titles[index].string, action: nil, keyEquivalent: "")
                shown.attributedTitle = titles[index]
                cell.usesItemFromMenu = false
                cell.menuItem = shown
            }
            selection.wrappedValue = values[index]
        }
    }
}

/// Segmented control where each segment shows a small picture beside its label.
struct PreviewSegmentedControl<Value: Hashable>: NSViewRepresentable {
    let accessibilityLabel: String
    @Binding var selection: Value
    let values: [Value]
    let option: (Value) -> PreviewOption

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl()
        control.trackingMode = .selectOne
        control.segmentStyle = .automatic
        control.target = context.coordinator
        control.action = #selector(Coordinator.choose(_:))
        control.setAccessibilityLabel(accessibilityLabel)
        control.setContentHuggingPriority(.required, for: .horizontal)
        rebuildSegments(of: control, coordinator: context.coordinator)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        if context.coordinator.values != values {
            rebuildSegments(of: control, coordinator: context.coordinator)
        }
        if let index = values.firstIndex(of: selection), control.selectedSegment != index {
            control.selectedSegment = index
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    private func rebuildSegments(of control: NSSegmentedControl, coordinator: Coordinator) {
        coordinator.values = values
        control.segmentCount = values.count
        for (index, value) in values.enumerated() {
            let preview = option(value)
            control.setLabel(preview.title, forSegment: index)
            control.setImage(preview.image, forSegment: index)
            control.setImageScaling(.scaleNone, forSegment: index)
            control.setToolTip(preview.subtitle, forSegment: index)
            control.setWidth(0, forSegment: index)
        }
        control.selectedSegment = values.firstIndex(of: selection) ?? -1
        control.invalidateIntrinsicContentSize()
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<Value>
        var values: [Value] = []

        init(selection: Binding<Value>) {
            self.selection = selection
        }

        @objc func choose(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard values.indices.contains(index) else { return }
            selection.wrappedValue = values[index]
        }
    }
}

// MARK: - Option previews

extension ReaderFontFamily {
    /// AppKit face for menus, matching what `font(size:weight:)` draws.
    func nsFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        func withDesign(_ design: NSFontDescriptor.SystemDesign) -> NSFont {
            guard let descriptor = system.fontDescriptor.withDesign(design) else { return system }
            return NSFont(descriptor: descriptor, size: size) ?? system
        }
        switch self {
        case .sans: return system
        case .serif: return withDesign(.serif)
        case .rounded: return withDesign(.rounded)
        case .mono: return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        case .terminal:
            let name = weight >= .semibold ? "Bergoom-Semibold" : "Bergoom-Regular"
            return NSFont(name: name, size: size) ?? NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        default:
            guard let family = installedFamilyName else { return system }
            let traits: NSFontTraitMask = weight >= .semibold ? .boldFontMask : []
            return NSFontManager.shared.font(withFamily: family, traits: traits, weight: 5, size: size)
                ?? NSFont(name: family, size: size)
                // New York ships as a system design rather than a named family.
                ?? (self == .classic ? withDesign(.serif) : system)
        }
    }

    @MainActor var previewOption: PreviewOption {
        PreviewOption(title: label, font: nsFont(size: 14))
    }
}

extension TypographyPreset {
    /// The face and weight the preset's headlines use (mirrors PresetPreview).
    private var headlineFace: (family: ReaderFontFamily, weight: NSFont.Weight) {
        switch self {
        case .editorial: return (.sans, .semibold)
        case .newsprint: return (.charter, .bold)
        case .drudgeReport: return (.mono, .semibold)
        case .magazine: return (.display, .regular)
        case .paperback: return (.palatino, .regular)
        case .novel: return (.iowan, .regular)
        case .wireService: return (.avenir, .regular)
        case .ticker: return (.terminal, .semibold)
        case .focus: return (.sans, .semibold)
        case .softRound: return (.rounded, .semibold)
        }
    }

    /// Menu row for the preset: its name in the headline face, then the
    /// reader and list faces it applies, each named in its own face, with the
    /// sizes text will actually be drawn at. Presets keep the user's sizes and
    /// type scale, so the sizes are the user's, the same for every preset.
    @MainActor func previewOption(readerSize: Double, listSize: Double) -> PreviewOption {
        let face = headlineFace
        let sampleSize: CGFloat = 12
        let caption = NSFont.menuFont(ofSize: 11)
        let muted = NSColor.secondaryLabelColor
        let detail = NSMutableAttributedString()
        func add(_ text: String, _ font: NSFont, _ color: NSColor = .labelColor) {
            detail.append(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color]))
        }
        add("Reader ", caption, muted)
        add("\(readerFamily.label) \(Self.points(readerSize))", readerFamily.nsFont(size: sampleSize))
        add("   List ", caption, muted)
        add("\(listFamily.label) \(Self.points(listSize))", listFamily.nsFont(size: sampleSize))
        return PreviewOption(
            title: label,
            font: face.family.nsFont(size: 14, weight: face.weight),
            subtitle: tagline,
            detail: detail
        )
    }

    private static func points(_ size: Double) -> String {
        let rounded = (size * 2).rounded() / 2
        return rounded == rounded.rounded() ? "\(Int(rounded)) pt" : String(format: "%.1f pt", rounded)
    }
}

extension ArticleListStyle {
    @MainActor var previewOption: PreviewOption {
        switch self {
        case .standard:
            return PreviewOption(title: label, subtitle: "One story per row with a thumbnail",
                                 image: PreviewGlyph.standardList)
        case .newspaper:
            return PreviewOption(title: label, subtitle: "Front-page columns",
                                 image: PreviewGlyph.newspaper)
        }
    }
}

extension ListDensity {
    @MainActor var previewOption: PreviewOption {
        switch self {
        case .comfortable:
            return PreviewOption(title: label, subtitle: "Roomy rows, two-line summaries",
                                 image: PreviewGlyph.comfortable)
        case .compact:
            return PreviewOption(title: label, subtitle: "Tight rows, one-line summaries",
                                 image: PreviewGlyph.compact)
        }
    }
}

/// Tiny template pictures of each list layout. Template images take the
/// control's text color, so they read in light, dark and selected states.
@MainActor
enum PreviewGlyph {
    /// 22 pt of drawing plus trailing room so a segment's label doesn't butt
    /// against its picture.
    static let size = NSSize(width: 27, height: 15)

    static let standardList = glyph([
        // Three rows: square thumbnail, headline, shorter summary line.
        CGRect(x: 0, y: 0.5, width: 4, height: 4), CGRect(x: 6, y: 0.5, width: 16, height: 1.6),
        CGRect(x: 6, y: 3, width: 10, height: 1.2),
        CGRect(x: 0, y: 5.5, width: 4, height: 4), CGRect(x: 6, y: 5.5, width: 16, height: 1.6),
        CGRect(x: 6, y: 8, width: 12, height: 1.2),
        CGRect(x: 0, y: 10.5, width: 4, height: 4), CGRect(x: 6, y: 10.5, width: 16, height: 1.6),
        CGRect(x: 6, y: 13, width: 9, height: 1.2)
    ])

    static let newspaper: NSImage = {
        // Masthead, then a lead image and three columns of text.
        var rects = [CGRect(x: 0, y: 0, width: 22, height: 2.4),
                     CGRect(x: 0, y: 4, width: 6.4, height: 4)]
        for column in 0..<3 {
            let x = Double(column) * 7.8
            let start = column == 0 ? 9.5 : 4.0
            var y = start
            while y < 14.5 {
                rects.append(CGRect(x: x, y: y, width: 6.4, height: 1))
                y += 2
            }
        }
        return glyph(rects)
    }()

    static let comfortable = glyph([
        CGRect(x: 0, y: 0.5, width: 22, height: 2), CGRect(x: 0, y: 3.5, width: 15, height: 1.2),
        CGRect(x: 0, y: 6.5, width: 22, height: 2), CGRect(x: 0, y: 9.5, width: 17, height: 1.2),
        CGRect(x: 0, y: 12.5, width: 22, height: 2)
    ])

    static let compact = glyph((0..<5).map { row in
        CGRect(x: 0, y: 0.5 + Double(row) * 3, width: row.isMultiple(of: 2) ? 22 : 18, height: 1.6)
    })

    private static func glyph(_ rects: [CGRect]) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.setFill()
            for rect in rects {
                NSBezierPath(roundedRect: rect, xRadius: min(0.8, rect.height / 2),
                             yRadius: min(0.8, rect.height / 2)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
