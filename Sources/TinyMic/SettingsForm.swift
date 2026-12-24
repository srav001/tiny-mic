import AppKit

/// The settings window has a fixed width. Keep the interactive sections in place while status,
/// permissions and the last transcript change, so a live update doesn't disturb keyboard focus.
final class SettingsForm: NSView {
    private let controller: DictationController
    private let menuChanged: () -> Void
    private let status = NSTextField(labelWithString: "")
    private let header = Card()
    private let error = Card.line(color: .systemRed)
    private var permissions: Card?
    private let dictation = Card("Dictation")
    private lazy var transcript = Card("Last dictation")
    private lazy var lastText = Card.line(selectable: true)
    private lazy var timing = Card.line(color: .secondaryLabelColor)
    private let footer = Card()
    private var displayed: Content?

    // A phase change updates one label. Only changes here can move or replace sections.
    private struct Content: Equatable {
        let error: String?
        let granted: Set<Permission>
        let restart: Bool
        let text: String
        let timing: String
    }

    override var isFlipped: Bool { true }

    init(controller: DictationController, menuChanged: @escaping () -> Void) {
        self.controller = controller
        self.menuChanged = menuChanged
        super.init(frame: .zero)
        let settings = controller.settings

        func toggle(_ on: Bool, _ action: Selector) -> NSSwitch {
            let toggle = NSSwitch()
            toggle.controlSize = .mini
            toggle.state = on ? .on : .off
            toggle.target = self
            toggle.action = action
            return toggle
        }

        dictation.row("Hotkey", Picker(HotkeyKey.allCases.map(\.title), selected: settings.hotkey.title) {
            controller.setHotkey(HotkeyKey.allCases[$0])
        })
        dictation.row("Mode", Picker(HotkeyMode.allCases.map(\.title), selected: settings.hotkeyMode.title) {
            controller.setHotkeyMode(HotkeyMode.allCases[$0])
        })
        let language = AppSettings.languages.first { $0.code == settings.language }?.name
        dictation.row("Language", Picker(AppSettings.languages.map(\.name), selected: language) {
            settings.language = AppSettings.languages[$0].code
        })
        dictation.row("Keep fillers (um, uh) and false starts", toggle(settings.verbatim, #selector(setVerbatim)))
        footer.row("Show in menu bar", toggle(settings.showInMenuBar, #selector(toggleMenu)))
        footer.addFooter()
        status.font = .boldSystemFont(ofSize: 13)
        refresh()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func setVerbatim(_ sender: NSSwitch) { controller.settings.verbatim = sender.state == .on }
    @objc private func toggleMenu(_ sender: NSSwitch) {
        controller.settings.showInMenuBar = sender.state == .on
        menuChanged()
    }
    @objc private func allow(_ sender: NSButton) { controller.request(Permission.allCases[sender.tag]) }

    private var statusText: String {
        let settings = controller.settings
        switch controller.phase {
        case .recording: return "Listening…"
        case .transcribing: return "Transcribing…"
        case .idle:
            guard controller.granted.contains(.inputMonitoring) else { return "Hotkey needs Input Monitoring" }
            guard controller.hotkeyActive else { return "Hotkey unavailable" }
            return "\(settings.hotkeyMode == .toggle ? "Press" : "Hold") \(settings.hotkey.title) to dictate"
        }
    }

    // AppKit tracks the @Observable values read in layout for the lifetime of this view.
    override func layout() {
        super.layout()
        refresh()
    }

    private func refresh() {
        let title = statusText
        if status.stringValue != title { status.stringValue = title }
        let content = Content(error: controller.error, granted: controller.granted,
                              restart: controller.needsHotkeyRestart,
                              text: controller.lastText, timing: controller.lastTiming)
        guard displayed != content else { return }
        if displayed == nil || displayed?.error != content.error {
            error.stringValue = content.error ?? ""
            header.lines(status, error)
        }
        if displayed?.granted != content.granted || displayed?.restart != content.restart {
            permissions = makePermissions(content)
        }
        // Preserve selection on a timing-only update, never across different transcripts.
        if !content.text.isEmpty, displayed?.text != content.text || displayed?.timing != content.timing {
            if lastText.stringValue != content.text {
                lastText.abortEditing()
                lastText.stringValue = content.text
            }
            timing.stringValue = content.timing
            transcript.lines(lastText, timing)
        }
        displayed = content
        let cards = [header, permissions, dictation, content.text.isEmpty ? nil : transcript, footer].compactMap { $0 }
        if subviews != cards { subviews = cards }
        var y: CGFloat = 0
        for card in cards {
            y += card === footer ? 10 : 20
            card.frame = NSRect(x: 20, y: y, width: 420, height: card.height)
            y += card.height
        }
        if window == nil {
            setFrameSize(formSize)
        } else if formSize != frame.size {
            // Resize ancestors after layout, using the latest content even if another change arrived.
            Task { @MainActor [weak self] in self?.fitWindow() }
        }
    }

    private func makePermissions(_ content: Content) -> Card? {
        guard content.granted.count < Permission.allCases.count || content.restart else { return nil }
        let card = Card("Permissions")
        for (index, permission) in Permission.allCases.enumerated() {
            if content.granted.contains(permission) {
                let check = NSImageView()
                check.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Allowed")
                check.contentTintColor = .systemGreen
                card.row(permission.title, check, detail: permission.purpose)
            } else {
                let button = NSButton(title: "Allow…", target: self, action: #selector(allow))
                button.tag = index
                card.row(permission.title, button, detail: permission.purpose)
            }
        }
        if content.restart { card.text(Card.line("Quit and reopen TinyMic to start listening for the hotkey.")) }
        return card
    }

    private var formSize: NSSize { NSSize(width: 460, height: footer.frame.maxY + 20) }

    /// Keep the top edge in place as the form grows, and scroll only if it no longer fits.
    func fitWindow() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        if frame.size != formSize { setFrameSize(formSize) }
        var frame = window.frameRect(forContentRect: bounds)
        enclosingScrollView?.hasVerticalScroller = frame.height > screen.visibleFrame.height
        frame.size.height = min(frame.height, screen.visibleFrame.height)
        frame.origin.x = window.frame.minX
        let top = min(window.frame.maxY, screen.visibleFrame.maxY)
        frame.origin.y = max(top - frame.height, screen.visibleFrame.minY)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }
}

/// A grouped section: optional heading, rounded rows, optional footer. The 420 pt card has
/// 10 pt insets; text fields get 2 extra points per side for their own internal padding.
private final class Card: NSView {
    private let top: CGFloat
    private var y: CGFloat
    private var bottom: CGFloat = 0
    private var dividers: [CGFloat] = []
    private let rows = CALayer()
    override var isFlipped: Bool { true }
    var height: CGFloat { bottom + (y * 2).rounded() / 2 }

    init(_ title: String? = nil) {
        top = title == nil ? 0 : 36
        y = top
        super.init(frame: .zero)
        wantsLayer = true
        rows.cornerRadius = 12
        if let title { label(title, at: 10).font = .systemFont(ofSize: 13, weight: .semibold) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    private func beginRow() {
        if y > top {
            dividers.append(height)
            y += 1
        }
    }

    static func line(_ value: String = "", color: NSColor = .labelColor, selectable: Bool = false) -> NSTextField {
        let field = selectable ? Transcript(wrappingLabelWithString: value) : NSTextField(wrappingLabelWithString: value)
        if selectable {
            field.wantsLayer = true
            field.layerContentsRedrawPolicy = .onSetNeedsDisplay
        }
        field.preferredMaxLayoutWidth = 400
        field.textColor = color
        field.isSelectable = selectable
        return field
    }

    func lines(_ fields: NSTextField...) {
        y = top
        dividers.removeAll(keepingCapacity: true)
        for field in fields {
            field.isHidden = field.stringValue.isEmpty
            if !field.isHidden { text(field) }
        }
        needsDisplay = true
    }

    func text(_ field: NSTextField) {
        beginRow()
        field.frame = NSRect(x: 8, y: height + 10, width: 404, height: field.intrinsicContentSize.height)
        if field.superview == nil { addSubview(field) }
        y += field.frame.height + 20
    }

    func row(_ name: String, _ control: NSControl, detail: String? = nil) {
        beginRow()
        let title = label(name, at: height + 10)
        // Pop-ups and buttons expose the cell to VoiceOver; switches expose the control.
        let element: NSAccessibilityProtocol = control.cell ?? control
        let center: CGFloat
        if let detail {
            label(detail, at: height + 28, small: true)
            element.setAccessibilityLabel(control is NSButton ? "Allow \(name)" : "\(name) allowed")
            element.setAccessibilityHelp(detail)
            control.sizeToFit()
            center = height + 18
            y += 52
        } else {
            element.setAccessibilityLabel(name)
            title.cell?.setAccessibilityElement(false)
            title.addGestureRecognizer(NSClickGestureRecognizer(target: control, action: #selector(NSControl.performClick(_:))))
            // Match the original grouped form's fractional row spacing on Retina displays.
            if control is NSSwitch {
                control.setFrameSize(NSSize(width: 36, height: 16))
                center = height + 18.5
                y += 36.5
            } else {
                center = (y * 2).rounded(.down) / 2 + 18.5
                y += 37.25
            }
        }
        control.setFrameOrigin(NSPoint(x: 410 - control.frame.width, y: center - control.frame.height / 2))
        addSubview(control)
    }

    func addFooter() {
        let button = NSButton(title: "Quit TinyMic", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        button.sizeToFit()
        button.setFrameOrigin(NSPoint(x: 410 - button.frame.width, y: height + 10))
        label("Reopen TinyMic from Spotlight or Applications.", at: height + 15, small: true)
        addSubview(button)
        bottom = 34
    }

    @discardableResult private func label(_ text: String, at y: CGFloat, small: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        if small {
            field.font = .systemFont(ofSize: 11)
            field.textColor = .secondaryLabelColor
        }
        field.frame = NSRect(x: 8, y: y, width: 404, height: small ? 14 : 16)
        addSubview(field)
        return field
    }

    // Let the compositor fill the rounded rows. Repainting them in draw(_:) on resize cost
    // another 42 MiB of temporary graphics memory. Resolve system colors on every appearance change.
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        // The rows are plain layers: without this they animate behind the already resized text.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if rows.superlayer == nil { layer?.insertSublayer(rows, at: 0) }
        rows.frame = NSRect(x: 0, y: top, width: bounds.width, height: bounds.height - top - bottom)
        rows.backgroundColor = NSColor.quaternarySystemFill.cgColor
        rows.sublayers = dividers.map { y in
            let line = CALayer()
            line.frame = NSRect(x: 10, y: y - top, width: 400, height: 1)
            line.backgroundColor = NSColor.tertiarySystemFill.cgColor
            return line
        }
        CATransaction.commit()
    }
}

private final class Picker: NSPopUpButton {
    private let changed: (Int) -> Void

    init(_ items: [String], selected: String?, changed: @escaping (Int) -> Void) {
        self.changed = changed
        super.init(frame: .zero, pullsDown: false)
        cell = PickerCell(textCell: "", pullsDown: false)
        alignment = .right
        addItems(withTitles: items)
        if let selected { selectItem(withTitle: selected) }
        target = self
        action = #selector(pick)
        fitSelection()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    @objc private func pick() {
        fitSelection()
        changed(indexOfSelectedItem)
    }

    // Size only the selected title, not every menu item. Leave room for the native arrow.
    private func fitSelection() {
        let titleWidth = (title as NSString).size(withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 13)]).width
        let width = 48 + (2 * titleWidth).rounded(.down) / 2
        frame = NSRect(x: frame.maxX - width, y: frame.minY, width: width, height: 24)
    }
}

/// Preserve AppKit's native pop-up arrow and menu; in a grouped form only the arrow has a bezel.
private final class PickerCell: NSPopUpButtonCell {
    override func drawBezel(withFrame frame: NSRect, in control: NSView) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: NSRect(x: frame.maxX - 23.5, y: frame.midY - 10, width: 20, height: 20)).addClip()
        super.drawBezel(withFrame: frame, in: control)
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Draw the native selectable text once into its own layer. AppKit's default backing redrew
/// long transcripts on scroll and allocated another 42 MiB of graphics memory.
private final class Transcript: NSTextField {
    override var wantsUpdateLayer: Bool { false }
    override func makeBackingLayer() -> CALayer { CALayer() }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        layer?.contentsScale = window?.backingScaleFactor ?? 1
        layer?.setNeedsDisplay()
    }
}
