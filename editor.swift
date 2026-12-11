import AppKit
import UniformTypeIdentifiers

enum Mark {
    case rect(CGRect, NSColor, CGFloat)
    case oval(CGRect, NSColor, CGFloat)
    case arrow(CGPoint, CGPoint, NSColor, CGFloat)
    case pen([CGPoint], NSColor, CGFloat)
    case text(CGPoint, String, NSColor, CGFloat)
}

enum DrawTool {
    case move, rect, oval, arrow, pen, text
}

struct ShotItem {
    var image: NSImage
    var suggestedURL: URL
    /// AppKit 全局坐标：截图在屏幕上的位置（点），编辑器就地贴在这里。
    var anchorRect: NSRect
}

func imagePoint(view: CGPoint, imageRect: CGRect, imageSize: CGSize) -> CGPoint {
    guard imageRect.width > 0, imageRect.height > 0 else { return view }
    return CGPoint(
        x: (view.x - imageRect.minX) * imageSize.width / imageRect.width,
        y: (view.y - imageRect.minY) * imageSize.height / imageRect.height
    )
}

func pixelSize(of image: NSImage) -> CGSize {
    for rep in image.representations where rep.pixelsWide > 0 && rep.pixelsHigh > 0 {
        return CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
    }
    return image.size
}

func primaryScreen() -> NSScreen {
    NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.main ?? NSScreen.screens[0]
}

/// AppKit（左下原点）→ screencapture / Quartz（主屏左上原点）。
func quartzRect(fromCocoa rect: NSRect) -> CGRect {
    let primary = primaryScreen()
    return CGRect(
        x: rect.minX,
        y: primary.frame.maxY - rect.maxY,
        width: rect.width,
        height: rect.height
    )
}

func cocoaRect(fromQuartz rect: CGRect) -> NSRect {
    let primary = primaryScreen()
    return NSRect(
        x: rect.minX,
        y: primary.frame.maxY - rect.maxY,
        width: rect.width,
        height: rect.height
    )
}

func screencaptureR(_ cocoa: NSRect) -> String {
    let q = quartzRect(fromCocoa: cocoa)
    return "\(Int(q.minX.rounded())),\(Int(q.minY.rounded())),\(Int(q.width.rounded())),\(Int(q.height.rounded()))"
}

var openEditors: [ShotEditor] = []
var editorOwnsRunLoop = false

func showEditors(_ shots: [ShotItem]) {
    for shot in shots {
        let editor = ShotEditor(shot: shot)
        openEditors.append(editor)
        editor.onClose = { [weak editor] in
            guard let editor else { return }
            openEditors.removeAll { $0 === editor }
            if editorOwnsRunLoop, openEditors.isEmpty {
                NSApp.stop(nil)
            }
        }
        editor.show()
    }
    NSApp.setActivationPolicy(.accessory)
    NSApp.activate(ignoringOtherApps: true)
    if !NSApp.isRunning {
        editorOwnsRunLoop = true
        NSApp.run()
    }
}

// MARK: - Region / window pickers

func pickRegion() -> NSRect? {
    let picker = RegionPicker()
    return picker.run()
}

func pickWindow() -> (id: CGWindowID, bounds: NSRect)? {
    let picker = WindowPicker()
    return picker.run()
}

private final class RegionPicker {
    private var windows: [NSWindow] = []
    private var result: NSRect?
    private var done = false
    private var dragStart: NSPoint?
    private var dragCurrent: NSPoint?
    private weak var activeOverlay: RegionOverlay?

    func run() -> NSRect? {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            let overlay = RegionOverlay(frame: screen.frame)
            overlay.picker = self
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.contentView = overlay
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.ignoresMouseEvents = false
            window.setFrame(screen.frame, display: true)
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
        }
        windows.first?.makeKeyAndOrderFront(nil)
        while !done {
            while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        return result
    }

    fileprivate func cancel() {
        result = nil
        done = true
    }

    fileprivate func beginDrag(at point: NSPoint, overlay: RegionOverlay) {
        dragStart = point
        dragCurrent = point
        activeOverlay = overlay
        refreshOverlays()
    }

    fileprivate func drag(to point: NSPoint) {
        dragCurrent = point
        refreshOverlays()
    }

    fileprivate func endDrag(at point: NSPoint) {
        dragCurrent = point
        defer {
            dragStart = nil
            dragCurrent = nil
            activeOverlay = nil
        }
        guard let start = dragStart else { return }
        let rect = box(start, point)
        guard rect.width >= 4, rect.height >= 4 else { return }
        result = rect
        done = true
    }

    private func refreshOverlays() {
        let selection: NSRect?
        if let start = dragStart, let current = dragCurrent {
            selection = box(start, current)
        } else {
            selection = nil
        }
        for window in windows {
            (window.contentView as? RegionOverlay)?.selection = selection
            window.contentView?.needsDisplay = true
        }
    }
}

private final class RegionOverlay: NSView {
    weak var picker: RegionPicker?
    var selection: NSRect?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    override func viewDidMoveToWindow() {
        window?.makeFirstResponder(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds)
        if let selection, let window {
            path.append(NSBezierPath(rect: window.convertFromScreen(selection)))
            path.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.45).setFill()
        path.fill()
        if let selection, let window {
            let local = window.convertFromScreen(selection)
            NSColor.systemRed.setStroke()
            let border = NSBezierPath(rect: local.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1
            border.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let screenPoint = window!.convertToScreen(NSRect(origin: convert(event.locationInWindow, from: nil), size: .zero)).origin
        picker?.beginDrag(at: screenPoint, overlay: self)
    }

    override func mouseDragged(with event: NSEvent) {
        let screenPoint = window!.convertToScreen(NSRect(origin: convert(event.locationInWindow, from: nil), size: .zero)).origin
        picker?.drag(to: screenPoint)
    }

    override func mouseUp(with event: NSEvent) {
        let screenPoint = window!.convertToScreen(NSRect(origin: convert(event.locationInWindow, from: nil), size: .zero)).origin
        picker?.endDrag(at: screenPoint)
    }

    override func cancelOperation(_ sender: Any?) {
        picker?.cancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { picker?.cancel(); return }
        super.keyDown(with: event)
    }
}

private final class WindowPicker {
    private var windows: [NSWindow] = []
    private var result: (CGWindowID, NSRect)?
    private var done = false
    private var highlight: NSRect?

    func run() -> (id: CGWindowID, bounds: NSRect)? {
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            let overlay = WindowOverlay(frame: screen.frame)
            overlay.picker = self
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.contentView = overlay
            window.isOpaque = false
            window.backgroundColor = .clear
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.acceptsMouseMovedEvents = true
            window.setFrame(screen.frame, display: true)
            window.makeKeyAndOrderFront(nil)
            windows.append(window)
        }
        while !done {
            while let event = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        if let result { return (result.0, result.1) }
        return nil
    }

    fileprivate func cancel() {
        result = nil
        done = true
    }

    fileprivate func move(to screenPoint: NSPoint) {
        guard let hit = windowUnder(screenPoint) else {
            highlight = nil
            refresh()
            return
        }
        highlight = hit.bounds
        refresh()
    }

    fileprivate func click(at screenPoint: NSPoint) {
        guard let hit = windowUnder(screenPoint) else { return }
        result = (hit.id, hit.bounds)
        done = true
    }

    private func refresh() {
        for window in windows {
            (window.contentView as? WindowOverlay)?.highlight = highlight
            window.contentView?.needsDisplay = true
        }
    }

    private func windowUnder(_ point: NSPoint) -> (id: CGWindowID, bounds: NSRect)? {
        let qPoint = quartzRect(fromCocoa: NSRect(origin: point, size: NSSize(width: 1, height: 1)))
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for entry in info {
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            if let owner = entry[kCGWindowOwnerName as String] as? String, owner == "Snaply" { continue }
            guard let idNum = entry[kCGWindowNumber as String] as? NSNumber,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let x = (boundsDict["X"] as? NSNumber)?.doubleValue,
                  let y = (boundsDict["Y"] as? NSNumber)?.doubleValue,
                  let w = (boundsDict["Width"] as? NSNumber)?.doubleValue,
                  let h = (boundsDict["Height"] as? NSNumber)?.doubleValue else { continue }
            let quartz = CGRect(x: x, y: y, width: w, height: h)
            if quartz.contains(CGPoint(x: qPoint.minX, y: qPoint.minY)) {
                return (CGWindowID(idNum.uint32Value), cocoaRect(fromQuartz: quartz))
            }
        }
        return nil
    }
}

private final class WindowOverlay: NSView {
    weak var picker: WindowPicker?
    var highlight: NSRect?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        window?.makeFirstResponder(self)
        window?.acceptsMouseMovedEvents = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.25).setFill()
        bounds.fill()
        guard let highlight, let window else { return }
        let local = window.convertFromScreen(highlight)
        NSColor.systemBlue.withAlphaComponent(0.2).setFill()
        local.fill()
        NSColor.systemBlue.setStroke()
        let border = NSBezierPath(rect: local.insetBy(dx: 0.5, dy: 0.5))
        border.lineWidth = 2
        border.stroke()
    }

    override func mouseMoved(with event: NSEvent) {
        let screenPoint = window!.convertToScreen(NSRect(origin: convert(event.locationInWindow, from: nil), size: .zero)).origin
        picker?.move(to: screenPoint)
    }

    override func mouseDown(with event: NSEvent) {
        let screenPoint = window!.convertToScreen(NSRect(origin: convert(event.locationInWindow, from: nil), size: .zero)).origin
        picker?.click(at: screenPoint)
    }

    override func cancelOperation(_ sender: Any?) {
        picker?.cancel()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { picker?.cancel(); return }
        super.keyDown(with: event)
    }
}

// MARK: - Floating editor

/// 无边框面板默认不能成为 key window，文字输入会失效。
private final class EditorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class ShotEditor: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    let image: NSImage
    let pixels: CGSize
    let suggestedURL: URL
    let anchorRect: NSRect
    var onClose: (() -> Void)?

    private let panel: EditorPanel
    private let canvas: ShotCanvas
    private var toolButtons: [(DrawTool, NSButton)] = []
    private var colorButtons: [(NSColor, NSButton)] = []
    private let statusLabel = NSTextField(labelWithString: "")
    private var shieldWindows: [NSWindow] = []
    private var closed = false
    private let toolbarHeight: CGFloat = 46
    private var moveDragOrigin: NSPoint?

    init(shot: ShotItem) {
        self.image = shot.image
        self.pixels = pixelSize(of: shot.image)
        self.suggestedURL = shot.suggestedURL
        self.anchorRect = shot.anchorRect
        canvas = ShotCanvas(image: shot.image, pixels: pixelSize(of: shot.image))
        panel = EditorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        super.init()
        canvas.editor = self
        buildPanel()
    }

    func show() {
        showShields()
        layoutInPlace()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        panel.makeFirstResponder(canvas)
    }

    private func buildPanel() {
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.appearance = NSAppearance(named: .darkAqua)

        let toolbar = NSStackView()
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 6
        toolbar.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = NSColor(calibratedWhite: 0.12, alpha: 0.92).cgColor
        toolbar.layer?.cornerRadius = 8

        func tool(_ title: String, _ tool: DrawTool) -> NSButton {
            let button = NSButton(title: title, target: self, action: #selector(pickTool(_:)))
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .rounded
            button.tag = toolButtons.count
            toolButtons.append((tool, button))
            return button
        }
        toolbar.addArrangedSubview(tool("移动", .move))
        toolbar.addArrangedSubview(tool("矩形", .rect))
        toolbar.addArrangedSubview(tool("椭圆", .oval))
        toolbar.addArrangedSubview(tool("箭头", .arrow))
        toolbar.addArrangedSubview(tool("画笔", .pen))
        toolbar.addArrangedSubview(tool("文字", .text))

        let colors: [NSColor] = [.systemRed, .systemOrange, .systemGreen, .systemBlue, .white, .black]
        for color in colors {
            let swatch = NSImage(size: NSSize(width: 14, height: 14), flipped: false) { rect in
                color.setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
                return true
            }
            let button = NSButton(image: swatch, target: self, action: #selector(pickColor(_:)))
            button.bezelStyle = .circular
            button.setButtonType(.pushOnPushOff)
            button.imagePosition = .imageOnly
            button.tag = colorButtons.count
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(equalToConstant: 22).isActive = true
            button.heightAnchor.constraint(equalToConstant: 22).isActive = true
            colorButtons.append((color, button))
            toolbar.addArrangedSubview(button)
        }

        let undo = NSButton(title: "撤销", target: self, action: #selector(undoMark(_:)))
        let copy = NSButton(title: "复制", target: self, action: #selector(copyShot(_:)))
        let save = NSButton(title: "保存", target: self, action: #selector(saveShot(_:)))
        let close = NSButton(title: "关闭", target: self, action: #selector(closeShot(_:)))
        for button in [undo, copy, save, close] {
            button.bezelStyle = .rounded
            toolbar.addArrangedSubview(button)
        }
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        toolbar.addArrangedSubview(statusLabel)

        let content = NSView()
        content.wantsLayer = true
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.wantsLayer = true
        canvas.layer?.shadowColor = NSColor.black.cgColor
        canvas.layer?.shadowOpacity = 0.35
        canvas.layer?.shadowRadius = 8
        canvas.layer?.shadowOffset = CGSize(width: 0, height: -2)
        content.addSubview(canvas)
        content.addSubview(toolbar)

        let imageW = max(anchorRect.width, 1)
        let imageH = max(anchorRect.height, 1)
        NSLayoutConstraint.activate([
            canvas.topAnchor.constraint(equalTo: content.topAnchor),
            canvas.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            canvas.widthAnchor.constraint(equalToConstant: imageW),
            canvas.heightAnchor.constraint(equalToConstant: imageH),
            toolbar.topAnchor.constraint(equalTo: canvas.bottomAnchor, constant: 8),
            toolbar.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: toolbarHeight),
            toolbar.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor),
            toolbar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        panel.contentView = content
        canvas.tool = .move
        canvas.color = .systemRed
        refreshChrome()
    }

    func beginMove(at screenPoint: NSPoint) {
        moveDragOrigin = screenPoint
        NSCursor.closedHand.set()
    }

    func continueMove(to screenPoint: NSPoint) {
        guard let origin = moveDragOrigin else { return }
        let dx = screenPoint.x - origin.x
        let dy = screenPoint.y - origin.y
        moveDragOrigin = screenPoint
        var frame = panel.frame
        frame.origin.x += dx
        frame.origin.y += dy
        panel.setFrame(frame, display: true)
    }

    func endMove() {
        moveDragOrigin = nil
        panel.invalidateCursorRects(for: canvas)
    }

    func prepareTextInput() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    private func layoutInPlace() {
        let imageW = max(anchorRect.width, 1)
        let imageH = max(anchorRect.height, 1)
        let toolbarW: CGFloat = 560
        let contentW = max(imageW, toolbarW)
        let gap: CGFloat = 8
        let contentH = imageH + gap + toolbarHeight

        guard let content = panel.contentView,
              let canvasView = content.subviews.first,
              let toolbar = content.subviews.last else { return }

        let screen = NSScreen.screens.first {
            NSMouseInRect(NSPoint(x: anchorRect.midX, y: anchorRect.midY), $0.frame, false)
        } ?? NSScreen.main ?? primaryScreen()
        let visible = screen.visibleFrame

        // Prefer toolbar under the shot; flip above if it would leave the visible area.
        let toolbarBelow = anchorRect.minY - gap - toolbarHeight >= visible.minY
        content.constraints.forEach { content.removeConstraint($0) }
        canvasView.translatesAutoresizingMaskIntoConstraints = false
        toolbar.translatesAutoresizingMaskIntoConstraints = false

        if toolbarBelow {
            NSLayoutConstraint.activate([
                canvasView.topAnchor.constraint(equalTo: content.topAnchor),
                canvasView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                canvasView.widthAnchor.constraint(equalToConstant: imageW),
                canvasView.heightAnchor.constraint(equalToConstant: imageH),
                toolbar.topAnchor.constraint(equalTo: canvasView.bottomAnchor, constant: gap),
                toolbar.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                toolbar.heightAnchor.constraint(equalToConstant: toolbarHeight),
                toolbar.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor),
                toolbar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor),
                toolbar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        } else {
            NSLayoutConstraint.activate([
                toolbar.topAnchor.constraint(equalTo: content.topAnchor),
                toolbar.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                toolbar.heightAnchor.constraint(equalToConstant: toolbarHeight),
                toolbar.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor),
                toolbar.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor),
                canvasView.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: gap),
                canvasView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                canvasView.widthAnchor.constraint(equalToConstant: imageW),
                canvasView.heightAnchor.constraint(equalToConstant: imageH),
                canvasView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            ])
        }

        var panelX = anchorRect.minX + (imageW - contentW) / 2
        panelX = min(max(panelX, visible.minX), max(visible.minX, visible.maxX - contentW))
        let panelY = toolbarBelow
            ? anchorRect.minY - gap - toolbarHeight
            : anchorRect.minY
        panel.setFrame(NSRect(x: panelX, y: panelY, width: contentW, height: contentH), display: true)
    }

    private func showShields() {
        for screen in NSScreen.screens {
            let shield = NSWindow(
                contentRect: screen.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false,
                screen: screen
            )
            let view = ShieldView(frame: screen.frame)
            view.onClick = { [weak self] in self?.closeShot(nil) }
            shield.contentView = view
            shield.isOpaque = false
            shield.backgroundColor = .clear
            shield.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue - 1)
            shield.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            shield.ignoresMouseEvents = false
            shield.setFrame(screen.frame, display: true)
            shield.orderFront(nil)
            shieldWindows.append(shield)
        }
    }

    private func dismissShields() {
        shieldWindows.forEach { $0.orderOut(nil) }
        shieldWindows.removeAll()
    }

    func fittedRect(in bounds: NSRect) -> NSRect {
        bounds
    }

    func refreshChrome() {
        for (tool, button) in toolButtons {
            let on = tool == canvas.tool
            button.state = on ? .on : .off
            button.font = .systemFont(ofSize: 13, weight: on ? .bold : .regular)
        }
        for (color, button) in colorButtons {
            button.state = color === canvas.color ? .on : .off
        }
        panel.invalidateCursorRects(for: canvas)
    }

    func note(_ text: String) {
        statusLabel.stringValue = text
    }

    @objc func pickTool(_ sender: NSButton) {
        canvas.commitText()
        canvas.tool = toolButtons[sender.tag].0
        refreshChrome()
    }

    @objc func pickColor(_ sender: NSButton) {
        canvas.color = colorButtons[sender.tag].0
        refreshChrome()
    }

    @objc func undoMark(_ sender: Any?) {
        canvas.commitText()
        guard !canvas.marks.isEmpty else { return }
        canvas.marks.removeLast()
        canvas.needsDisplay = true
        note("")
    }

    @objc func copyShot(_ sender: Any?) {
        canvas.commitText()
        guard let rep = canvas.renderedRep() else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if let tiff = rep.representation(using: .tiff, properties: [:]), let image = NSImage(data: tiff) {
            pasteboard.writeObjects([image])
        }
        if let png = rep.representation(using: .png, properties: [:]) {
            pasteboard.setData(png, forType: .png)
        }
        note("已复制")
    }

    @objc func saveShot(_ sender: Any?) {
        canvas.commitText()
        let save = NSSavePanel()
        save.allowedContentTypes = [.png]
        save.canCreateDirectories = true
        save.directoryURL = suggestedURL.deletingLastPathComponent()
        save.nameFieldStringValue = suggestedURL.lastPathComponent
        save.beginSheetModal(for: panel) { [weak self] response in
            guard response == .OK, let self, let url = save.url, let rep = self.canvas.renderedRep(),
                  let png = rep.representation(using: .png, properties: [:]) else { return }
            do {
                try png.write(to: url)
                self.note("已保存")
                print(url.path)
            } catch {
                self.note("保存失败")
            }
        }
    }

    @objc func closeShot(_ sender: Any?) {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard !closed else { return }
        closed = true
        dismissShields()
        canvas.commitText()
        onClose?()
    }
}

private final class ShieldView: NSView {
    var onClick: (() -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.4).setFill()
        bounds.fill()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?()
    }
}

final class ShotCanvas: NSView, NSTextFieldDelegate {
    let image: NSImage
    let pixels: CGSize
    weak var editor: ShotEditor?
    var marks: [Mark] = []
    var draft: Mark?
    var tool: DrawTool = .move
    var color: NSColor = .systemRed
    private var textField: NSTextField?
    private var anchor: CGPoint?
    private var spaceDown = false
    private var movingPanel = false

    init(image: NSImage, pixels: CGSize) {
        self.image = image
        self.pixels = pixels
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { false }

    private var wantsMove: Bool { tool == .move || spaceDown }

    override func resetCursorRects() {
        let cursor: NSCursor
        if wantsMove {
            cursor = .openHand
        } else if tool == .text {
            cursor = .iBeam
        } else {
            cursor = .crosshair
        }
        addCursorRect(bounds, cursor: cursor)
    }

    func fitted() -> NSRect {
        editor?.fittedRect(in: bounds) ?? bounds
    }

    func toImage(_ point: NSPoint) -> CGPoint {
        imagePoint(view: point, imageRect: fitted(), imageSize: pixels)
    }

    func strokeWidth() -> CGFloat {
        let fitted = fitted()
        guard fitted.width > 1 else { return 4 }
        return 3 * pixels.width / fitted.width
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = fitted()
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        let scale = rect.width / max(pixels.width, 1)
        for mark in marks + (draft.map { [$0] } ?? []) {
            draw(mark, scale: scale, origin: CGPoint(x: rect.minX, y: rect.minY))
        }
    }

    func renderedRep() -> NSBitmapImageRep? {
        let width = max(Int(pixels.width.rounded()), 1)
        let height = max(Int(pixels.height.rounded()), 1)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height), from: .zero, operation: .copy, fraction: 1)
        for mark in marks {
            draw(mark, scale: 1, origin: .zero)
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    private func draw(_ mark: Mark, scale: CGFloat, origin: CGPoint) {
        func map(_ point: CGPoint) -> CGPoint {
            CGPoint(x: origin.x + point.x * scale, y: origin.y + point.y * scale)
        }
        switch mark {
        case .rect(let rect, let color, let width), .oval(let rect, let color, let width):
            let path = NSBezierPath(rect: NSRect(
                x: origin.x + rect.minX * scale,
                y: origin.y + rect.minY * scale,
                width: rect.width * scale,
                height: rect.height * scale
            ))
            if case .oval = mark {
                path.removeAllPoints()
                path.appendOval(in: NSRect(
                    x: origin.x + rect.minX * scale,
                    y: origin.y + rect.minY * scale,
                    width: rect.width * scale,
                    height: rect.height * scale
                ))
            }
            path.lineWidth = max(width * scale, 1)
            color.setStroke()
            path.stroke()
        case .arrow(let from, let to, let color, let width):
            let start = map(from)
            let end = map(to)
            let line = NSBezierPath()
            line.move(to: start)
            line.line(to: end)
            line.lineWidth = max(width * scale, 1)
            line.lineCapStyle = .round
            color.setStroke()
            line.stroke()
            let angle = atan2(end.y - start.y, end.x - start.x)
            let head = max(width * scale * 4, 8)
            let left = CGPoint(x: end.x - head * cos(angle - 0.4), y: end.y - head * sin(angle - 0.4))
            let right = CGPoint(x: end.x - head * cos(angle + 0.4), y: end.y - head * sin(angle + 0.4))
            let triangle = NSBezierPath()
            triangle.move(to: end)
            triangle.line(to: left)
            triangle.line(to: right)
            triangle.close()
            color.setFill()
            triangle.fill()
        case .pen(let points, let color, let width):
            guard let first = points.first else { return }
            let path = NSBezierPath()
            path.move(to: map(first))
            for point in points.dropFirst() { path.line(to: map(point)) }
            path.lineWidth = max(width * scale, 1)
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            color.setStroke()
            path.stroke()
        case .text(let point, let string, let color, let size):
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: max(size * scale, 1), weight: .semibold),
                .foregroundColor: color,
            ]
            (string as NSString).draw(at: map(point), withAttributes: attrs)
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        commitText()
        if wantsMove {
            movingPanel = true
            editor?.beginMove(at: NSEvent.mouseLocation)
            return
        }
        let point = toImage(convert(event.locationInWindow, from: nil))
        anchor = point
        let width = strokeWidth()
        switch tool {
        case .move:
            break
        case .pen:
            draft = .pen([point], color, width)
        case .text:
            beginText(at: convert(event.locationInWindow, from: nil))
            anchor = nil
        default:
            draft = nil
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if movingPanel {
            editor?.continueMove(to: NSEvent.mouseLocation)
            return
        }
        guard let anchor, tool != .text, tool != .move else { return }
        let point = toImage(convert(event.locationInWindow, from: nil))
        let width = strokeWidth()
        switch tool {
        case .move:
            break
        case .rect:
            draft = .rect(box(anchor, point), color, width)
        case .oval:
            draft = .oval(box(anchor, point), color, width)
        case .arrow:
            draft = .arrow(anchor, point, color, width)
        case .pen:
            if case .pen(var points, let color, let width) = draft {
                points.append(point)
                draft = .pen(points, color, width)
            }
        case .text:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if movingPanel {
            movingPanel = false
            editor?.endMove()
            return
        }
        defer {
            anchor = nil
            draft = nil
            needsDisplay = true
        }
        guard let draft else { return }
        switch draft {
        case .rect(let rect, _, _), .oval(let rect, _, _):
            guard rect.width > 2, rect.height > 2 else { return }
        case .arrow(let from, let to, _, _):
            guard hypot(to.x - from.x, to.y - from.y) > 2 else { return }
        case .pen(let points, _, _):
            guard points.count > 1 else { return }
        case .text:
            return
        }
        marks.append(draft)
        editor?.note("")
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            spaceDown = false
            window?.invalidateCursorRects(for: self)
            return
        }
        super.keyUp(with: event)
    }

    func beginText(at viewPoint: NSPoint) {
        editor?.prepareTextInput()
        let field = NSTextField(frame: NSRect(x: viewPoint.x, y: viewPoint.y - 14, width: 280, height: 28))
        field.font = .systemFont(ofSize: 20, weight: .semibold)
        field.textColor = color
        field.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = false
        field.isBordered = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.delegate = self
        addSubview(field)
        textField = field
        window?.makeKeyAndOrderFront(nil)
        // 延后一拍，等面板真正成为 key 后再抢焦点，否则输入会落到别处。
        DispatchQueue.main.async { [weak self, weak field] in
            guard let self, let field, self.textField === field else { return }
            self.window?.makeFirstResponder(field)
        }
    }

    func commitText() {
        guard let field = textField else { return }
        let string = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !string.isEmpty {
            let origin = toImage(NSPoint(x: field.frame.minX, y: field.frame.minY))
            let scale = fitted().width / max(pixels.width, 1)
            marks.append(.text(origin, string, field.textColor ?? color, 20 / max(scale, 0.01)))
        }
        field.removeFromSuperview()
        textField = nil
        needsDisplay = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitText()
            window?.makeFirstResponder(self)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            textField?.removeFromSuperview()
            textField = nil
            window?.makeFirstResponder(self)
            return true
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        if textField != nil {
            textField?.removeFromSuperview()
            textField = nil
            needsDisplay = true
            window?.makeFirstResponder(self)
            return
        }
        editor?.closeShot(sender)
    }

    override func keyDown(with event: NSEvent) {
        if textField != nil { return }
        if event.keyCode == 49 {
            spaceDown = true
            window?.invalidateCursorRects(for: self)
            return
        }
        guard event.modifierFlags.contains(.command) else {
            super.keyDown(with: event)
            return
        }
        switch event.charactersIgnoringModifiers {
        case "c": editor?.copyShot(nil)
        case "s": editor?.saveShot(nil)
        case "z": editor?.undoMark(nil)
        default: super.keyDown(with: event)
        }
    }
}

func box(_ a: CGPoint, _ b: CGPoint) -> CGRect {
    CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
}
