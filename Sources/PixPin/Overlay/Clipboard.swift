//
//  Clipboard.swift
//  PixPin
//
//  ⌘C / ⇧C / 工具栏「复制全部」最后那一步。
//

import AppKit

enum Clipboard {

    /// 把文本写进剪贴板。空串不写，返回 false。
    @discardableResult
    static func write(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
