#!/usr/bin/env bash
#
# package_app.sh — swift build 之后组装出可以申请屏幕录制权限的 PixPin.app。
#
#   用法：Scripts/package_app.sh [debug|release]
#   默认 release。产物在 .build/PixPin.app。
#
# 为什么必须打成 .app：NSScreenCaptureUsageDescription 必须在 bundle 的 Info.plist 里，
# 裸 `swift run` 的可执行文件没有 bundle，系统不会弹出屏幕录制授权对话框。
#
# 结构：
#   PixPin.app/Contents/Info.plist
#   PixPin.app/Contents/MacOS/PixPin
#   PixPin.app/Contents/Frameworks/libonnxruntime.dylib   （Vendor 里有才拷）
#   PixPin.app/Contents/Resources/models/                 （模型目录，内容由下载脚本填）
#
set -euo pipefail

CONFIG="${1:-release}"
[[ "$CONFIG" == "debug" || "$CONFIG" == "release" ]] || { echo "用法: $0 [debug|release]" >&2; exit 1; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

APP_NAME="PixPin"
BUNDLE="$REPO_ROOT/.build/$APP_NAME.app"
VENDOR_LIB="$REPO_ROOT/Vendor/onnxruntime/lib"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }

# --- 1. 编译 ----------------------------------------------------------------
log "swift build -c $CONFIG"
swift build -c "$CONFIG"

BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
BINARY="$BIN_DIR/$APP_NAME"
[[ -x "$BINARY" ]] || { echo "找不到可执行文件：$BINARY" >&2; exit 1; }

# --- 2. 组装 bundle ---------------------------------------------------------
log "组装 $BUNDLE"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" \
         "$BUNDLE/Contents/Resources/models" \
         "$BUNDLE/Contents/Frameworks"

cp "$REPO_ROOT/App/Info.plist" "$BUNDLE/Contents/Info.plist"
cp "$BINARY" "$BUNDLE/Contents/MacOS/$APP_NAME"
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"

# 模型权重（Scripts/download_models.sh 的产物，可能还不存在）。
if [[ -d "$REPO_ROOT/Models" ]]; then
  log "拷贝 Models/ → Resources/models/"
  cp -R "$REPO_ROOT/Models/." "$BUNDLE/Contents/Resources/models/"
else
  warn "Models/ 不存在，打出来的 .app 里没有权重，启动后识别功能不可用。"
fi

# --- 3. ONNX Runtime dylib --------------------------------------------------
if [[ -d "$VENDOR_LIB" ]]; then
  log "拷贝 ONNX Runtime → Contents/Frameworks/"
  # 跟随软链接，把真实文件拷进去，再统一命名成 libonnxruntime.dylib。
  for f in "$VENDOR_LIB"/libonnxruntime*.dylib; do
    [[ -e "$f" ]] || continue
    cp -L "$f" "$BUNDLE/Contents/Frameworks/$(basename "$f")"
  done
  pushd "$BUNDLE/Contents/Frameworks" >/dev/null
  if [[ ! -e libonnxruntime.dylib ]]; then
    versioned="$(find . -maxdepth 1 -name 'libonnxruntime.*.dylib' | head -1)"
    [[ -n "$versioned" ]] && mv "$versioned" libonnxruntime.dylib
  fi
  # install_name 改成 @rpath 形式，配合下面给主程序加的 LC_RPATH。
  install_name_tool -id "@rpath/libonnxruntime.dylib" libonnxruntime.dylib
  codesign --force --sign - --timestamp=none libonnxruntime.dylib
  popd >/dev/null
else
  warn "Vendor/onnxruntime 不存在，先跑 Scripts/fetch_onnxruntime.sh。"
  warn "没有 dylib 的 .app 照样能启动与定格，只是 ORTRuntime 会抛 runtimeUnavailable。"
fi

# --- 4. rpath ---------------------------------------------------------------
# 可执行文件在 Contents/MacOS/，dylib 在 Contents/Frameworks/。
# 即使这次没拷 dylib 也先把 rpath 加上，之后直接丢一个进去就能用。
log "修正 rpath"
if ! otool -l "$BUNDLE/Contents/MacOS/$APP_NAME" | grep -q '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$BUNDLE/Contents/MacOS/$APP_NAME"
fi

# SwiftPM 会把 .build 目录写进 rpath，发布版里删掉，免得加载到构建产物。
while read -r stale; do
  [[ -n "$stale" ]] || continue
  install_name_tool -delete_rpath "$stale" "$BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null || true
done < <(otool -l "$BUNDLE/Contents/MacOS/$APP_NAME" \
         | awk '/LC_RPATH/{f=1} f && /path /{print $2; f=0}' \
         | grep -E '/\.build/' || true)

# --- 5. ad-hoc 签名 ---------------------------------------------------------
# 必须签名，否则 TCC 认不出稳定身份，每次重新编译都会重新申请屏幕录制权限。
log "ad-hoc 签名"
codesign --force --deep --sign - --timestamp=none \
         --options runtime \
         --identifier "com.pixpin.ocr" \
         "$BUNDLE"
codesign --verify --verbose=2 "$BUNDLE"

log "完成：$BUNDLE"
printf '\n运行：open %q\n' "$BUNDLE"
printf '首次运行需要在「系统设置 → 隐私与安全性 → 屏幕录制」里勾选 PixPin。\n'
printf '重新打包后如果权限失效，把列表里的旧条目删掉再重新授权。\n'
