//
//  OverlayWindow.swift
//  PixPin
//
//  每块屏幕一个无边框全屏窗口：透明、置顶、收鼠标与键盘。
//  窗口 frame 就是 `NSScreen.frame`，所以 view 坐标 == 该屏幕的逻辑坐标（减去屏幕原点）。
//

import AppKit

@MainActor
final class OverlayWindow: NSWindow {

    init(screenFrame: CGRect) {
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        // 盖在 Dock、菜单栏和全屏应用之上。
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        // 覆盖层是临时 UI，不参与窗口状态恢复。
        isRestorable = false
        setFrame(screenFrame, display: false)
    }

    /// 无边框窗口默认不能成为 key window，但我们需要收 Esc / ⌘C。
    override var canBecomeKey: Bool { true }

    override var canBecomeMain: Bool { false }
}
