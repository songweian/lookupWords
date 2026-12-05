//
//  main.swift
//  PixPin
//
//  LSUIElement（menu bar accessory）启动入口，不建主窗口、不进 Dock。
//

import AppKit

let application = NSApplication.shared
let delegate = AppDelegate()

application.delegate = delegate
// Info.plist 里已经有 LSUIElement=true；裸 `swift run` 没有 bundle，
// 这里再设一次保证两种启动方式行为一致。
application.setActivationPolicy(.accessory)
application.run()
