//
//  OverlayView.swift
//  PixPin
//
//  单屏覆盖层。状态机只有三态：
//
//    idle ──mouseDown──▶ dragging ──mouseUp（够大）──▶ frozen
//                             └──mouseUp（太小）──▶ 收起
//
//  idle/dragging：整屏画定格图 + 压暗，拖拽矩形里不压暗，光标十字。
//  frozen：选区边框 + 工具栏**立即**出现（不等识别）；识别回来后贴热区，
//          命中热区切 I-beam，拖拽按阅读顺序连续划选，双击选一个单元，
//          ⌘C 复制选中、⇧C 复制全部、⌘A 全选、Esc 退出。
//

import AppKit

@MainActor
final class OverlayView: NSView {

    enum Phase: Equatable {
        case idle
        case dragging
        case frozen
    }

    // MARK: - 外部注入

    weak var controller: OverlayController?

    /// 这块屏幕的定格画面。抓帧失败的屏幕是 `nil`，此时只压暗、不允许选区。
    var capturedFrame: CapturedFrame?

    /// 这块屏幕在 AppKit 全局坐标里的 frame。view 坐标 = 全局坐标 - 这个原点。
    var screenLogicalFrame: CGRect = .zero

    // MARK: - 状态

    private(set) var phase: Phase = .idle

    /// 定格后的选区，view 坐标（逻辑点）。
    private(set) var selectionRect: CGRect = .zero

    /// 选区在整屏物理像素里的矩形，由 ``OverlayController`` 回填，热区换算要用。
    var selectionPixelRect: CGRect = .zero

    private let style: OverlayStyle
    private var dragOrigin: CGPoint = .zero
    private var dragCurrent: CGPoint = .zero

    private var layout: TextLayout = .empty
    private var selectedRange: ClosedRange<Int>?
    private var textAnchor: CGPoint?
    private var isTextDragging = false

    private var activeCursor: NSCursor = .crosshair
    private let toolbar: OverlayToolbarView
    private var statusResetWorkItem: DispatchWorkItem?

    // MARK: - 构造

    init(style: OverlayStyle) {
        self.style = style
        self.toolbar = OverlayToolbarView(style: style)
        super.init(frame: .zero)

        toolbar.isHidden = true
        toolbar.onCopyAll = { [weak self] in self?.copyAllAndDismiss() }
        toolbar.onCancel = { [weak self] in self?.requestDismiss() }
        addSubview(toolbar)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("OverlayView 只用代码构造")
    }

    // MARK: - 坐标换算

    /// view 坐标 → AppKit 全局逻辑坐标。
    func toGlobal(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x + screenLogicalFrame.minX, y: point.y + screenLogicalFrame.minY)
    }

    /// view 坐标矩形 → AppKit 全局逻辑矩形。
    func toGlobal(_ rect: CGRect) -> CGRect {
        rect.offsetBy(dx: screenLogicalFrame.minX, dy: screenLogicalFrame.minY)
    }

    /// AppKit 全局逻辑坐标 → view 坐标。
    func toLocal(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - screenLogicalFrame.minX, y: point.y - screenLogicalFrame.minY)
    }

    // MARK: - 绘制

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        if let image = capturedFrame?.cgImage {
            ctx.draw(image, in: bounds)
        } else {
            // 没抓到画面的屏幕：铺一层接近透明的底色，保证窗口能收事件。
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.001).cgColor)
            ctx.fill(bounds)
        }

        let hole = highlightedRegion
        drawDim(hole: hole, in: ctx)
        if !hole.isEmpty {
            drawBorder(around: hole, in: ctx)
        }
        drawSelectionHighlight(in: ctx)
    }

    /// 当前不压暗的区域：拖拽中是实时矩形，定格后是选区。
    private var highlightedRegion: CGRect {
        switch phase {
        case .idle:
            return .zero
        case .dragging:
            return normalizedDragRect
        case .frozen:
            return selectionRect
        }
    }

    private var normalizedDragRect: CGRect {
        CGRect(
            x: min(dragOrigin.x, dragCurrent.x),
            y: min(dragOrigin.y, dragCurrent.y),
            width: abs(dragCurrent.x - dragOrigin.x),
            height: abs(dragCurrent.y - dragOrigin.y)
        )
    }

    private func drawDim(hole: CGRect, in ctx: CGContext) {
        let path = CGMutablePath()
        path.addRect(bounds)
        if !hole.isEmpty { path.addRect(hole) }
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(style.dimColor.cgColor)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()
    }

    private func drawBorder(around rect: CGRect, in ctx: CGContext) {
        let width = style.borderWidth
        ctx.saveGState()
        ctx.setStrokeColor(style.borderColor.cgColor)
        ctx.setLineWidth(width)
        ctx.stroke(rect.insetBy(dx: -width / 2, dy: -width / 2))
        ctx.restoreGState()
    }

    private func drawSelectionHighlight(in ctx: CGContext) {
        guard let range = selectedRange else { return }
        let quads = layout.quads(in: range)
        guard !quads.isEmpty else { return }

        ctx.saveGState()
        ctx.setFillColor(style.highlightColor.cgColor)
        let path = CGMutablePath()
        for quad in quads {
            let points = quad.points.map(toLocal)
            path.move(to: points[0])
            path.addLine(to: points[1])
            path.addLine(to: points[2])
            path.addLine(to: points[3])
            path.closeSubpath()
        }
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
    }

    // MARK: - 鼠标

    override var acceptsFirstResponder: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .cursorUpdate],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func mouseEntered(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func cursorUpdate(with event: NSEvent) {
        activeCursor.set()
    }

    override func resetCursorRects() {
        discardCursorRects()
        addCursorRect(bounds, cursor: activeCursor)
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        switch phase {
        case .idle, .dragging:
            guard capturedFrame != nil else { return }
            phase = .dragging
            dragOrigin = point
            dragCurrent = point
            needsDisplay = true

        case .frozen:
            guard selectionRect.contains(point) else { return }
            if event.clickCount >= 2 {
                selectZone(at: point)
                return
            }
            isTextDragging = true
            textAnchor = toGlobal(point)
            selectedRange = nil
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        switch phase {
        case .dragging:
            dragCurrent = point
            needsDisplay = true

        case .frozen:
            guard isTextDragging, let anchor = textAnchor, !layout.isEmpty else { return }
            selectedRange = layout.selectionRange(from: anchor, to: toGlobal(point))
            needsDisplay = true

        case .idle:
            break
        }
        updateCursor(at: point)
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)

        switch phase {
        case .dragging:
            dragCurrent = point
            let rect = normalizedDragRect
            if rect.width < style.minSelectionSide || rect.height < style.minSelectionSide {
                // 误触的单击：直接收起，不定格。
                requestDismiss()
            } else {
                freeze(selection: rect)
            }

        case .frozen:
            isTextDragging = false

        case .idle:
            break
        }
        updateCursor(at: point)
    }

    // MARK: - 定格

    /// 主线程同步完成：改状态 → 摆工具栏 → **强制上屏** → 再通知控制器去派识别。
    ///
    /// 顺序很重要，识别是异步的，边框和工具栏必须先出现。
    private func freeze(selection rect: CGRect) {
        phase = .frozen
        selectionRect = rect.integral
        selectedRange = nil
        textAnchor = nil
        layout = .empty

        toolbar.isHidden = false
        toolbar.setCopyAllEnabled(false)
        toolbar.setStatus("识别中…")
        layoutToolbar()

        needsDisplay = true
        // 不等下一次 runloop：边框与工具栏当帧可见。
        displayIfNeeded()
        window?.displayIfNeeded()

        controller?.overlayView(self, didFreeze: selectionRect)
    }

    private func layoutToolbar() {
        guard !toolbar.isHidden else { return }
        let size = toolbar.preferredSize
        let gap = style.toolbarGap
        let inset = style.screenInset

        var y = selectionRect.minY - gap - size.height
        if y < inset {
            y = selectionRect.maxY + gap
        }
        if y + size.height > bounds.height - inset {
            // 上下都放不下：贴在选区内部的下沿。
            y = max(inset, selectionRect.minY + gap)
        }

        var x = selectionRect.maxX - size.width
        x = min(max(inset, x), max(inset, bounds.width - size.width - inset))

        toolbar.frame = CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    // MARK: - 识别结果

    /// 识别成功：贴热区。
    func applyLayout(_ layout: TextLayout) {
        self.layout = layout
        selectedRange = nil
        if layout.isEmpty {
            toolbar.setCopyAllEnabled(false)
            toolbar.setStatus("未识别到文字")
        } else {
            toolbar.setCopyAllEnabled(true)
            toolbar.setStatus("拖拽划词 · ⌘C 复制选中 · ⇧C 复制全部")
        }
        layoutToolbar()
        needsDisplay = true
        refreshCursorAtMouse()
    }

    /// 识别不可用：定格画面保持可用，只把工具栏状态改掉。
    func markRecognitionUnavailable(reason: String) {
        layout = .empty
        selectedRange = nil
        toolbar.setCopyAllEnabled(false)
        toolbar.setStatus("识别不可用：\(reason)", tint: NSColor.systemOrange)
        layoutToolbar()
        needsDisplay = true
        refreshCursorAtMouse()
    }

    // MARK: - 键盘

    override func keyDown(with event: NSEvent) {
        if handleKey(event) { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleKey(event)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        // Esc：任何状态下都退出。
        if event.keyCode == 53 {
            requestDismiss()
            return true
        }
        guard phase == .frozen else { return false }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased()

        switch (flags, key) {
        case ([.command], "c"):
            copySelection()
            return true
        case ([.shift], "c"):
            copyAll()
            return true
        case ([.command], "a"):
            selectAllText()
            return true
        default:
            return false
        }
    }

    // MARK: - 选择与复制

    private func selectZone(at point: CGPoint) {
        guard !layout.isEmpty else { return }
        let global = toGlobal(point)
        selectedRange = layout.zoneRange(at: global, slop: style.hitTestSlop)
        needsDisplay = true
    }

    private func selectAllText() {
        guard let range = layout.fullRange else { return }
        selectedRange = range
        needsDisplay = true
    }

    private func copySelection() {
        guard let range = selectedRange else {
            flashStatus("没有选中文字")
            NSSound.beep()
            return
        }
        let text = layout.text(for: range)
        guard Clipboard.write(text) else { return }
        flashStatus("已复制 \(text.count) 个字符")
    }

    private func copyAll() {
        guard !layout.plainText.isEmpty else {
            flashStatus("没有可复制的文字")
            NSSound.beep()
            return
        }
        guard Clipboard.write(layout.plainText) else { return }
        flashStatus("已复制全部 \(layout.plainText.count) 个字符")
    }

    private func copyAllAndDismiss() {
        guard !layout.plainText.isEmpty else {
            NSSound.beep()
            return
        }
        Clipboard.write(layout.plainText)
        requestDismiss()
    }

    private func flashStatus(_ text: String) {
        statusResetWorkItem?.cancel()
        toolbar.setStatus(text, tint: NSColor.systemGreen)
        layoutToolbar()
        let restore = layout.isEmpty ? "未识别到文字" : "拖拽划词 · ⌘C 复制选中 · ⇧C 复制全部"
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.phase == .frozen else { return }
            self.toolbar.setStatus(restore)
            self.layoutToolbar()
        }
        statusResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
    }

    private func requestDismiss() {
        statusResetWorkItem?.cancel()
        controller?.overlayViewDidRequestDismiss(self)
    }

    // MARK: - 光标

    private func updateCursor(at point: CGPoint) {
        let cursor = desiredCursor(at: point)
        guard cursor !== activeCursor else {
            cursor.set()
            return
        }
        activeCursor = cursor
        cursor.set()
        window?.invalidateCursorRects(for: self)
    }

    private func refreshCursorAtMouse() {
        guard let window else { return }
        updateCursor(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    private func desiredCursor(at point: CGPoint) -> NSCursor {
        switch phase {
        case .idle, .dragging:
            return capturedFrame == nil ? .arrow : .crosshair
        case .frozen:
            if !layout.isEmpty, layout.containsText(at: toGlobal(point), slop: style.hitTestSlop) {
                return .iBeam
            }
            return selectionRect.contains(point) ? .crosshair : .arrow
        }
    }
}
