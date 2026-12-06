//
//  main.swift
//  PixPin
//
//  LSUIElement（menu bar accessory）启动入口，不建主窗口、不进 Dock。
//

import AppKit

if CommandLine.arguments.dropFirst().first == "--vision-once" {
    let path = CommandLine.arguments.dropFirst(2).first ?? ""
    let padding = Int(CommandLine.arguments.dropFirst(3).first ?? "") ?? 0
    do {
        try VisionEngine.runWorker(imagePath: path, padding: padding)
        exit(0)
    } catch {
        fputs(String(describing: error) + "\n", stderr)
        exit(1)
    }
}

let application = NSApplication.shared
let delegate = AppDelegate()

application.delegate = delegate
// Info.plist 里已经有 LSUIElement=true；裸 `swift run` 没有 bundle，
// 这里再设一次保证两种启动方式行为一致。
application.setActivationPolicy(.accessory)
application.run()
