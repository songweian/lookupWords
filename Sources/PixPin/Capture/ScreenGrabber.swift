//
//  ScreenGrabber.swift
//  PixPin
//
//  ScreenCaptureKit 整屏抓帧。画面只停留在内存里（CGImage），**绝不落盘**。
//
//  抓帧必须在覆盖层窗口出现之前完成，否则抓到的是我们自己的压暗层；
//  为了防手滑，SCContentFilter 里也把本进程排除掉了。
//

import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import OSLog
import ScreenCaptureKit

/// 抓帧失败的原因。最常见的是没拿到「屏幕录制」授权。
public enum ScreenGrabError: Error, LocalizedError, Sendable {
    /// 系统里一块屏幕都没有。
    case noScreens
    /// `SCShareableContent` 里找不到这个 display（屏幕刚被拔掉 / 睡眠）。
    case displayNotFound(CGDirectDisplayID)
    /// `SCShareableContent` 或 `SCScreenshotManager` 报错，通常是权限问题。
    case captureFailed(String)
    /// 系统已经拒绝屏幕录制（`CGRequestScreenCaptureAccess` 返回 false，
    /// 或抓帧报 TCC -3801）。这时才可以出应用自己的对话框。
    case permissionDenied

    public var errorDescription: String? {
        switch self {
        case .noScreens:
            return "没有找到可用的显示器"
        case .displayNotFound(let id):
            return "显示器 \(id) 已不可用"
        case .permissionDenied:
            return "没有屏幕录制权限"
        case .captureFailed(let message):
            return "屏幕抓取失败：\(message)"
        }
    }

    /// 是否像是「没授权屏幕录制」。用来决定要不要引导用户去系统设置。
    public var looksLikePermissionDenied: Bool {
        if case .permissionDenied = self { return true }
        guard case .captureFailed(let message) = self else { return false }
        let lowered = message.lowercased()
        return lowered.contains("declined")
            || lowered.contains("permission")
            || lowered.contains("not authorized")
            || lowered.contains("-3801")
            || lowered.contains("tcc")
    }
}

/// 一块待抓屏幕的纯值描述。
///
/// `NSScreen` 不是 `Sendable`，所以主线程先把需要的三个数字摘出来，
/// 后面的异步抓帧只依赖这个结构体。
public struct ScreenTarget: Sendable, Hashable {
    public let displayID: CGDirectDisplayID

    /// 该屏幕在 AppKit 全局坐标里的 frame（逻辑点，左下原点，副屏可能是负数）。
    public let logicalFrame: CGRect

    /// `NSScreen.backingScaleFactor`。只用来请求抓帧尺寸，
    /// 真正的 `scale` 以抓回来的像素宽度实测为准。
    public let backingScale: CGFloat

    public init(displayID: CGDirectDisplayID, logicalFrame: CGRect, backingScale: CGFloat) {
        self.displayID = displayID
        self.logicalFrame = logicalFrame
        self.backingScale = backingScale
    }
}

/// 整屏抓帧。
public enum ScreenGrabber {

    static let logger = Logger(subsystem: "com.pixpin.ocr", category: "capture")

    // MARK: - 目标枚举（主线程）

    /// 当前所有屏幕。顺序与 `NSScreen.screens` 一致（第一个是主屏）。
    @MainActor
    public static func targets() -> [ScreenTarget] {
        NSScreen.screens.compactMap(target(for:))
    }

    /// 从 `NSScreen` 摘出抓帧需要的数字。
    @MainActor
    public static func target(for screen: NSScreen) -> ScreenTarget? {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return ScreenTarget(
            displayID: CGDirectDisplayID(number.uint32Value),
            logicalFrame: screen.frame,
            backingScale: screen.backingScaleFactor
        )
    }

    /// 全局逻辑点落在哪块屏幕上。鼠标在屏幕缝隙里时退回主屏。
    @MainActor
    public static func target(containing point: CGPoint) -> ScreenTarget? {
        let screens = NSScreen.screens
        let hit = screens.first { $0.frame.contains(point) } ?? screens.first
        return hit.flatMap(target(for:))
    }

    // MARK: - 抓帧

    /// 抓一块屏幕的整屏画面。
    ///
    /// 这里直接走 `SCShareableContent`。macOS 27 上这条 TCC 请求
    /// **不会弹系统授权框**（tccd：`kTCCServiceScreenCapture does not allow prompting`），
    /// 没授权时立刻 -3801。弹窗和登记 bundle 由调用方先做
    /// ``ScreenCapturePermission/ensureAccess()``，不要在这里用
    /// `CGPreflightScreenCaptureAccess` 提前返回。
    ///
    /// `scale` 用抓回来的像素宽度实测（`cgImage.width / logicalFrame.width`），
    /// 不信 `backingScaleFactor`：非整数缩放模式下两者不一致。
    public static func capture(_ target: ScreenTarget) async throws -> CapturedFrame {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
        } catch {
            throw ScreenGrabError.captureFailed(String(describing: error))
        }

        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            throw ScreenGrabError.displayNotFound(target.displayID)
        }

        // 把本进程排除掉：覆盖层窗口不该出现在定格画面里。
        let ownBundleID = Bundle.main.bundleIdentifier
        let excluded = content.applications.filter {
            $0.bundleIdentifier == ownBundleID || $0.processID == ProcessInfo.processInfo.processIdentifier
        }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: excluded,
            exceptingWindows: []
        )

        let configuration = SCStreamConfiguration()
        let scale = target.backingScale > 0 ? target.backingScale : 1
        configuration.width = max(1, Int((CGFloat(display.width) * scale).rounded()))
        configuration.height = max(1, Int((CGFloat(display.height) * scale).rounded()))
        configuration.captureResolution = .best
        configuration.scalesToFit = false
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB

        let image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
        } catch {
            throw ScreenGrabError.captureFailed(String(describing: error))
        }

        let measured = target.logicalFrame.width > 0
            ? CGFloat(image.width) / target.logicalFrame.width
            : scale
        return CapturedFrame(
            cgImage: image,
            screenID: target.displayID,
            logicalFrame: target.logicalFrame,
            scale: measured
        )
    }

    /// 并发尽力抓多块屏幕。
    ///
    /// 单块屏幕失败（比如刚被拔掉）不影响其它屏幕——少一块覆盖层也还能用。
    /// 没授权时每块都会失败，`frames` 为空，调用方据此引导用户去系统设置。
    ///
    /// - Returns: 成功的帧（顺序与 `targets` 一致）与第一个错误。
    public static func captureAvailable(
        _ targets: [ScreenTarget]
    ) async -> (frames: [CapturedFrame], error: ScreenGrabError?) {
        guard !targets.isEmpty else { return ([], .noScreens) }

        struct Outcome: Sendable {
            let index: Int
            let frame: CapturedFrame?
            let error: ScreenGrabError?
        }

        let outcomes = await withTaskGroup(of: Outcome.self) { group -> [Outcome] in
            for (index, target) in targets.enumerated() {
                group.addTask {
                    do {
                        return Outcome(index: index, frame: try await capture(target), error: nil)
                    } catch let error as ScreenGrabError {
                        return Outcome(index: index, frame: nil, error: error)
                    } catch {
                        return Outcome(
                            index: index,
                            frame: nil,
                            error: .captureFailed(String(describing: error))
                        )
                    }
                }
            }
            var collected: [Outcome] = []
            collected.reserveCapacity(targets.count)
            for await outcome in group { collected.append(outcome) }
            return collected.sorted { $0.index < $1.index }
        }

        let frames = outcomes.compactMap(\.frame)
        if frames.isEmpty {
            let executable = BundleRelaunch.executablePath
            for outcome in outcomes where outcome.error != nil {
                logger.error(
                    "抓帧失败：\(String(describing: outcome.error!), privacy: .public) 进程 \(executable, privacy: .public)"
                )
            }
        }
        return (frames, outcomes.compactMap(\.error).first)
    }
}
