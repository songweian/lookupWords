//
//  GlobalHotKey.swift
//  PixPin
//
//  Carbon `RegisterEventHotKey` 包装。
//
//  为什么不用 `NSEvent.addGlobalMonitorForEvents`：
//  那条路要「辅助功能」授权，而且在别的 App 全屏时经常收不到事件。
//  Carbon 热键是窗口服务器级别的注册，不需要任何授权，全屏应用里照样触发。
//

import AppKit
import Carbon.HIToolbox
import Foundation

/// 注册失败的原因。
struct GlobalHotKeyError: Error, CustomStringConvertible {
    let status: OSStatus
    var description: String { "RegisterEventHotKey 失败，OSStatus = \(status)" }
}

/// Carbon 句柄的持有者。
///
/// 单独拆一个非隔离的 class 是为了让 `deinit` 能访问这两个 `OpaquePointer`：
/// 全局 actor 隔离的类型（比如下面的 ``GlobalHotKey``）在 Swift 6 里
/// 不允许从 nonisolated deinit 读非 Sendable 属性。
private final class HotKeyTokens: @unchecked Sendable {
    var hotKeyRef: EventHotKeyRef?
    var handlerRef: EventHandlerRef?

    func invalidate() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        hotKeyRef = nil
        handlerRef = nil
    }

    deinit { invalidate() }
}

/// 一个进程级全局快捷键。
///
/// 实例被释放时自动注销，所以要把它存住（`AppDelegate` 持有）。
@MainActor
final class GlobalHotKey {

    /// ⇧⌘A —— 开始截图。
    static let captureKeyCode = UInt32(kVK_ANSI_A)
    static let captureModifiers = UInt32(cmdKey | shiftKey)

    private let tokens = HotKeyTokens()
    private let handler: () -> Void

    /// 人类可读的组合键描述，用在菜单与日志里。
    let displayName: String

    init(
        keyCode: UInt32,
        modifiers: UInt32,
        displayName: String,
        handler: @escaping () -> Void
    ) throws {
        self.handler = handler
        self.displayName = displayName

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()

        let installStatus = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, _, userData -> OSStatus in
                guard let userData else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated {
                    Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue().fire()
                }
                return noErr
            },
            1,
            &eventType,
            selfPointer,
            &tokens.handlerRef
        )
        guard installStatus == noErr else { throw GlobalHotKeyError(status: installStatus) }

        // signature/id 只要在进程内唯一即可。
        let hotKeyID = EventHotKeyID(signature: OSType(0x5050_4E31), id: 1)
        let registerStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &tokens.hotKeyRef
        )
        guard registerStatus == noErr else {
            tokens.invalidate()
            throw GlobalHotKeyError(status: registerStatus)
        }
    }

    /// 主动注销。`AppDelegate` 退出时调一次，不等 ARC。
    func invalidate() {
        tokens.invalidate()
    }

    private func fire() {
        handler()
    }
}
