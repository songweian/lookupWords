//
//  OverlayStyle+Chrome.swift
//  PixPin
//
//  ``OverlayStyle`` 定义在 Core/DetectionConfig.swift（共享契约文件）里，
//  那里只放了三个真正需要外部调节的旋钮（highlightAlpha / dimAlpha / hitTestSlop）。
//  覆盖层自己还需要一堆外观常量，但它们不该污染契约文件，
//  所以用 extension 补成**计算属性**（extension 加不了存储属性，这些值因此不可配置）。
//

import AppKit

extension OverlayStyle {

    // MARK: 颜色

    /// 划词高亮色：`systemBlue` + ``highlightAlpha``。
    public var highlightColor: NSColor {
        NSColor.systemBlue.withAlphaComponent(highlightAlpha)
    }

    /// 选区之外的压暗色。
    public var dimColor: NSColor {
        NSColor.black.withAlphaComponent(dimAlpha)
    }

    /// 选区边框色。
    public var borderColor: NSColor { NSColor.systemBlue }

    /// 工具栏背板色。
    public var toolbarBackgroundColor: NSColor {
        NSColor.black.withAlphaComponent(0.82)
    }

    // MARK: 尺寸（逻辑点）

    /// 选区边框宽度。
    public var borderWidth: CGFloat { 1.5 }

    /// 低于这个边长的拖拽视为误触，直接收起覆盖层而不是定格。
    public var minSelectionSide: CGFloat { 6 }

    /// 工具栏与选区边框之间的间距。
    public var toolbarGap: CGFloat { 8 }

    /// 工具栏圆角。
    public var toolbarCornerRadius: CGFloat { 8 }

    /// 工具栏距屏幕边缘的最小留白。
    public var screenInset: CGFloat { 6 }
}
