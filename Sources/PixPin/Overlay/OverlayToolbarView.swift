//
//  OverlayToolbarView.swift
//  PixPin
//
//  定格后贴在选区旁边的小工具栏：状态文字 + 「取消」+「复制全部」。
//  它必须在**识别之前**就出现，所以状态文字初始是「识别中…」，
//  识别回来再改成提示或「识别不可用」。
//

import AppKit

@MainActor
final class OverlayToolbarView: NSView {

    /// 点「复制全部」。
    var onCopyAll: (() -> Void)?

    /// 点「取消」。
    var onCancel: (() -> Void)?

    private let statusLabel = NSTextField(labelWithString: "")
    private let copyAllButton = NSButton()
    private let cancelButton = NSButton()
    private let stack = NSStackView()
    private var style = OverlayStyle.default

    // MARK: - 构造

    init(style: OverlayStyle) {
        self.style = style
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = style.toolbarCornerRadius
        layer?.backgroundColor = style.toolbarBackgroundColor.cgColor

        statusLabel.font = .systemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = NSColor.white.withAlphaComponent(0.85)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.maximumNumberOfLines = 1

        configure(cancelButton, title: "取消", action: #selector(cancelClicked))
        configure(copyAllButton, title: "复制全部", action: #selector(copyAllClicked))

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.addView(statusLabel, in: .leading)
        stack.addView(cancelButton, in: .trailing)
        stack.addView(copyAllButton, in: .trailing)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("OverlayToolbarView 只用代码构造")
    }

    private func configure(_ button: NSButton, title: String, action: Selector) {
        button.title = title
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.target = self
        button.action = action
    }

    // MARK: - 尺寸

    /// 自适应尺寸，由 ``OverlayView`` 用来摆位置。
    var preferredSize: CGSize {
        let fitting = stack.fittingSize
        return CGSize(width: ceil(fitting.width) + 20, height: max(26, ceil(fitting.height) + 10))
    }

    // MARK: - 状态

    /// 更新左侧状态文字。传空串会把标签藏掉。
    func setStatus(_ text: String, tint: NSColor? = nil) {
        statusLabel.stringValue = text
        statusLabel.textColor = tint ?? NSColor.white.withAlphaComponent(0.85)
        statusLabel.isHidden = text.isEmpty
        needsLayout = true
    }

    /// 识别不可用时把「复制全部」灰掉——没有文字可复制。
    func setCopyAllEnabled(_ enabled: Bool) {
        copyAllButton.isEnabled = enabled
    }

    // MARK: - 动作

    @objc private func copyAllClicked() { onCopyAll?() }

    @objc private func cancelClicked() { onCancel?() }
}
