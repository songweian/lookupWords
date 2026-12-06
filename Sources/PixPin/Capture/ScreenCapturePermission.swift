//
//  ScreenCapturePermission.swift
//  PixPin
//
//  屏幕录制的系统授权。只允许打包后的 PixPin.app 在用户点截图时调用。
//
//  macOS 27 上 `SCShareableContent` 走的 TCC 请求不会弹窗：
//  tccd 记的是「Service kTCCServiceScreenCapture does not allow prompting; returning denied.」
//  应用若这时先弹出自己的「无法截取屏幕」，系统对话框永远出不来，
//  当前 cdhash 也不会写进「屏幕录制」。
//
//  `CGPreflightScreenCaptureAccess` 同样不弹窗。已有一条旧签名的记录时，
//  它只说明「现在这份签名没被授权」，不能拿来提前返回。
//  登记 bundle、弹出系统对话框的是 `CGRequestScreenCaptureAccess()`。
//  它返回 false 表示系统已经拒绝（或旧记录不再重弹），这时才出自己的对话框。
//
//  swift test / `--vision-once` 不会进到这里的系统调用。
//

import AppKit
import CoreGraphics
import Foundation

enum ScreenCapturePermission {

    enum Access: Sendable {
        /// 当前进程已有屏幕录制权限，可以抓帧。
        case granted
        /// 系统已经拒绝当前这份签名，不会再弹窗。
        case denied
        /// 跑的不是 PixPin.app，不能拿这份进程去登记 TCC。
        case notPackagedApp
        /// 测试宿主或 Vision 子进程。不能弹 GUI，也不能申请屏幕录制。
        case skippedNonInteractive
    }

    /// 测试、`--vision-once` 为 false。为 false 时 ``ensureAccess()`` 不碰 CoreGraphics。
    static var allowsInteractivePrompt: Bool {
        if CommandLine.arguments.contains("--vision-once") { return false }

        let env = ProcessInfo.processInfo.environment
        let blockedKeys = [
            "XCTestConfigurationFilePath",
            "XCTestBundlePath",
            "XCTestSessionIdentifier",
            "SWIFT_TESTING",
            "SWIFT_TESTING_ENABLED",
        ]
        if blockedKeys.contains(where: { env[$0] != nil }) { return false }
        if NSClassFromString("XCTestCase") != nil { return false }

        // swift test 的宿主不是 PixPin。
        let name = URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent
        if name != "PixPin" { return false }
        return true
    }

    /// 是否应在 GUI 启动时预先向系统登记屏幕录制（不弹自己的错误框）。
    static var shouldPrimeAccessOnLaunch: Bool {
        allowsInteractivePrompt && BundleRelaunch.isRunningPackagedApp
    }

    /// 首次进入 `.app` GUI 时在后台调用一次，优先于用户点截图。
    ///
    /// 已授权时不弹窗；未决定时会出系统对话框。用户若拒绝，点截图时走 ``ensureAccess()`` 的 `.denied`。
    /// 不先调用 `CGPreflightScreenCaptureAccess`，避免在 stale 旧签名记录时提前放弃弹窗机会。
    @MainActor
    @discardableResult
    static func primeAccessOnLaunch() -> Bool {
        guard shouldPrimeAccessOnLaunch else { return false }
        NSApp.activate()
        _ = CGRequestScreenCaptureAccess()
        return true
    }

    /// 复制到剪贴板 / 对话框里的 TCC 重置命令（开发时 cdhash 变化后常用）。
    static let tccResetCommand = "tccutil reset ScreenCapture com.pixpin.ocr"

    /// 让 **.app 进程** 向系统要屏幕录制权限。
    ///
    /// 已授权时立刻返回 `.granted`（不再弹窗）。
    /// 还没决定时，`CGRequestScreenCaptureAccess` 会挡住直到用户处理完系统对话框。
    /// 调用方必须等这个函数返回之后，才能显示自己的对话框。
    @MainActor
    static func ensureAccess() -> Access {
        guard allowsInteractivePrompt else { return .skippedNonInteractive }
        // 裸二进制登记进去的是 DerivedData 路径，列表里不会出现名为 PixPin 的项。
        guard BundleRelaunch.isRunningPackagedApp else { return .notPackagedApp }

        // 不先调用 CGPreflightScreenCaptureAccess。
        // 预检为 false 时若直接出自己的对话框，系统授权永远不会发生。
        // 已授权时这次调用不弹窗；未决定时它才是会登记当前 bundle 的那个 API。
        NSApp.activate()
        if CGRequestScreenCaptureAccess() { return .granted }
        return .denied
    }
}
