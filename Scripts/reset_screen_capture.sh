#!/usr/bin/env bash
#
# 清掉 TCC 里 com.pixpin.ocr 的屏幕录制记录（含旧 cdhash 绑定）。
# 开发时每次重签 .app 后若勾选仍失败，在终端执行本脚本一次，再退出 PixPin 并重新 Run。
#
set -euo pipefail

BUNDLE_ID="com.pixpin.ocr"

echo "PixPin 开发：重置「屏幕录制」里 ${BUNDLE_ID} 的 TCC 记录"
echo ""

if command -v tccutil >/dev/null 2>&1; then
  tccutil reset ScreenCapture "$BUNDLE_ID" || true
  echo ""
  echo "已执行：tccutil reset ScreenCapture ${BUNDLE_ID}"
else
  echo "[warn] 未找到 tccutil。请到「系统设置 → 隐私与安全性 → 屏幕录制」手动删除 PixPin 条目。"
fi

echo ""
echo "下一步："
echo "  1. 完全退出菜单栏里的 PixPin（不是只关 Xcode）"
echo "  2. 在 Xcode 里重新 Run"
echo "  3. 首次启动或点截图时等待系统屏幕录制弹窗，勾选后若仍无效再退出并重开一次"