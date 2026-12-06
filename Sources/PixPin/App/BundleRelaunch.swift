//
//  BundleRelaunch.swift
//  PixPin
//
//  Xcode Run / `swift run` 出来的是 DerivedData 或 .build 里的裸二进制。
//  macOS 屏幕录制（TCC）认的是 bundle id，裸进程经常不进「屏幕录制」列表，
//  重编译一次签名就变，勾选也会失效。NSScreenCaptureUsageDescription 也只在 bundle 里生效。
//
//  所以：若当前进程不在 PixPin.app/Contents/MacOS/PixPin 里，就用
//  Scripts/package_app.sh 把这份二进制打成 .build/PixPin.app（com.pixpin.ocr），
//  再用 Launch Services 启动它，然后退出裸进程。二进制没变就不会重新签名。
//
//  不会转发的情况：已经在 .app 里、PIXPIN_LAUNCHED_BUNDLE=1、
//  `--vision-once`、XCTest / SWIFT_TESTING、可执行文件名不是 PixPin。
//  调试器跟不上被拉起的子进程。要断点时把 Scheme 的 Executable 指到
//  .build/PixPin.app；临时调试裸二进制则设置 PIXPIN_LAUNCHED_BUNDLE=1。
//

import Darwin
import Foundation

enum BundleRelaunch {

    /// 当前可执行文件的绝对路径。失败日志用它确认跑的是不是 `.app`。
    static var executablePath: String {
        currentExecutable()?.path ?? CommandLine.arguments.first ?? "unknown"
    }

    /// 正在跑的是 `PixPin.app`（bundle id `com.pixpin.ocr`），不是 DerivedData 里的裸二进制。
    static var isRunningPackagedApp: Bool {
        guard let executable = currentExecutable() else { return false }
        return isPackagedApp(executable)
    }

    /// 需要的话打包并启动 `.build/PixPin.app`，成功后直接结束当前进程。
    static func forwardIfNeeded() {
        guard shouldForwardToSignedApp() else { return }
        guard let executable = currentExecutable() else { return }
        guard let root = repositoryRoot() else {
            fail("找不到仓库根目录（Package.swift），无法打包 .app")
        }

        let script = root.appendingPathComponent("Scripts/package_app.sh")
        guard FileManager.default.fileExists(atPath: script.path) else {
            fail("找不到打包脚本 \(script.path)")
        }

        log("裸进程没有 bundle，正在准备 .build/PixPin.app")
        let package = Process()
        package.executableURL = URL(fileURLWithPath: "/bin/bash")
        package.arguments = [script.path, "debug", "--binary", executable.path]
        package.currentDirectoryURL = root
        do {
            try package.run()
        } catch {
            fail("无法执行打包脚本：\(error)")
        }
        package.waitUntilExit()
        guard package.terminationStatus == 0 else {
            fail("打包失败，退出码 \(package.terminationStatus)。屏幕录制权限需要带签名的 PixPin.app。")
        }

        let appURL = root.appendingPathComponent(".build/PixPin.app")
        let bundledExecutable = appURL.appendingPathComponent("Contents/MacOS/PixPin").path
        guard FileManager.default.isExecutableFile(atPath: bundledExecutable) else {
            fail("打包后找不到 \(bundledExecutable)")
        }

        terminatePreviousDevInstance(executablePath: bundledExecutable)

        log("启动 \(appURL.path)（Xcode 调试会话会在此结束，菜单栏里的才是 PixPin）")
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // -n 新实例，-g 不抢焦点。--env 防止 .app 再转发一次。
        // Launch Services 启动才能让「屏幕录制」列表显示名字 PixPin。
        open.arguments = [
            "-n", "-g",
            "--env", "PIXPIN_LAUNCHED_BUNDLE=1",
            appURL.path,
        ]
        do {
            try open.run()
        } catch {
            fail("无法启动 .app：\(error)")
        }
        open.waitUntilExit()
        guard open.terminationStatus == 0 else {
            fail("open 退出码 \(open.terminationStatus)，没有拉起 PixPin.app")
        }
        exit(0)
    }

    // MARK: - 是否转发

    /// 交互式的裸 `PixPin` 才转发。测试宿主和 Vision 子进程必须原样继续。
    private static func shouldForwardToSignedApp() -> Bool {
        if CommandLine.arguments.dropFirst().first == "--vision-once" {
            return false
        }

        let env = ProcessInfo.processInfo.environment
        if env["PIXPIN_LAUNCHED_BUNDLE"] == "1" { return false }
        if env["PIXPIN_VISION_INPROCESS"] == "1" { return false }
        if env["XCTestConfigurationFilePath"] != nil { return false }
        if env["XCTestBundlePath"] != nil { return false }
        if env["XCTestSessionIdentifier"] != nil { return false }
        if env["SWIFT_TESTING"] != nil { return false }
        if env["SWIFT_TESTING_ENABLED"] != nil { return false }
        if NSClassFromString("XCTestCase") != nil { return false }

        guard let executable = currentExecutable() else { return false }
        // swift test 的宿主是 swiftpm-testing-helper，不是 PixPin。
        if executable.lastPathComponent != "PixPin" { return false }
        if isPackagedApp(executable) { return false }
        return true
    }

    private static func isPackagedApp(_ executable: URL) -> Bool {
        let path = executable.resolvingSymlinksInPath().standardizedFileURL.path
        if path.hasSuffix("/PixPin.app/Contents/MacOS/PixPin") {
            return true
        }
        let bundleURL = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        return bundleURL.lastPathComponent == "PixPin.app"
            && Bundle.main.bundleIdentifier == "com.pixpin.ocr"
            && executable.lastPathComponent == "PixPin"
    }

    private static func currentExecutable() -> URL? {
        if let url = Bundle.main.executableURL {
            return url.resolvingSymlinksInPath()
        }
        guard let raw = CommandLine.arguments.first, !raw.isEmpty else { return nil }
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).resolvingSymlinksInPath()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(raw)
            .resolvingSymlinksInPath()
    }

    /// 本文件向上找到含 Package.swift 的目录。`#filePath` 编进二进制，DerivedData 里也能回到仓库。
    private static func repositoryRoot() -> URL? {
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let manager = FileManager.default
        for _ in 0..<8 {
            if manager.fileExists(atPath: directory.appendingPathComponent("Package.swift").path) {
                return directory
            }
            let parent = directory.deletingLastPathComponent()
            if parent.path == directory.path { return nil }
            directory = parent
        }
        return nil
    }

    // MARK: - 替换上一次的开发版

    /// 只结束 `.build/PixPin.app` 里的旧进程，避免菜单栏叠两个、快捷键被占着。
    private static func terminatePreviousDevInstance(executablePath: String) {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        var pids = processIDs(runningExecutable: executablePath).filter { $0 != selfPid }
        guard !pids.isEmpty else { return }
        for pid in pids {
            kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(1.5)
        while !pids.isEmpty, Date() < deadline {
            usleep(50_000)
            pids.removeAll { kill($0, 0) != 0 }
        }
        for pid in pids {
            kill(pid, SIGKILL)
        }
    }

    /// 用内核里的可执行文件路径匹配，不调用 `ps`。
    /// `ps -ww` 读取每个进程的参数区，碰到 Xcode 停住的调试进程会一直卡住。
    private static func processIDs(runningExecutable path: String) -> [Int32] {
        // 返回值是 pid 个数，buffersize 才是字节数。
        let needed = proc_listallpids(nil, 0)
        guard needed > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(needed) + 32)
        let written = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard written > 0 else { return [] }
        let count = min(Int(written), pids.count)
        let wanted = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var matches: [Int32] = []
        for pid in pids.prefix(count) where pid > 0 {
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { continue }
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            let exe = String(decoding: bytes, as: UTF8.self)
            if exe == wanted || URL(fileURLWithPath: exe).resolvingSymlinksInPath().path == wanted {
                matches.append(pid)
            }
        }
        return matches
    }

    private static func log(_ message: String) {
        fputs("PixPin: \(message)\n", stderr)
        fflush(stderr)
    }

    private static func fail(_ message: String) -> Never {
        log(message)
        exit(1)
    }
}
