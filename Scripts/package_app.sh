#!/usr/bin/env bash
#
# package_app.sh — 组装出可以申请屏幕录制权限的 PixPin.app。
#
#   用法：Scripts/package_app.sh [debug|release] [--binary PATH]
#   默认 release。产物在 .build/PixPin.app。
#
#   --binary  直接打包这份可执行文件，不再 swift build。
#             Xcode Run 的裸进程会这样调用，避免再编一遍、也避免打进另一份二进制。
#
# 为什么必须打成 .app：NSScreenCaptureUsageDescription 必须在 bundle 的 Info.plist 里，
# 裸二进制没有 bundle id，TCC 屏幕录制列表里不会出现稳定的「PixPin」。
#
# 可执行文件、Info.plist、entitlements、Vendor 里 ORT dylib 的 SHA256 都没变时不重新签名，
# 否则 ad-hoc 每次重签 cdhash 都会变，系统里旧勾选项对不上。
# 仅 Models/ 变化时只同步 Resources，不重签。
#
# debug 不加 Hardened Runtime（--options runtime），release 打包才加。
# entitlements 仍嵌入 disable-library-validation，release 下 ORT dlopen 需要它。
#
# 结构：
#   PixPin.app/Contents/Info.plist          CFBundleIdentifier = com.pixpin.ocr
#   PixPin.app/Contents/MacOS/PixPin        LC_RPATH = @executable_path/../Frameworks
#   PixPin.app/Contents/Frameworks/libonnxruntime.dylib   （Vendor 里有才拷，install name 为 @rpath）
#   PixPin.app/Contents/Resources/Models/                 （模型目录，内容由下载脚本填）
#
set -euo pipefail

CONFIG="release"
BINARY_OVERRIDE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    debug|release)
      CONFIG="$1"
      shift
      ;;
    --binary)
      [[ $# -ge 2 ]] || { echo "缺少 --binary 的路径" >&2; exit 1; }
      BINARY_OVERRIDE="$2"
      shift 2
      ;;
    -h|--help)
      echo "用法: $0 [debug|release] [--binary PATH]" >&2
      exit 0
      ;;
    *)
      echo "用法: $0 [debug|release] [--binary PATH]" >&2
      exit 1
      ;;
  esac
done

# 相对 --binary 要按调用时的工作目录解析，下面会 cd 到仓库根。
CALLER_PWD="$(pwd -P)"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"

APP_NAME="PixPin"
BUNDLE_ID="com.pixpin.ocr"
BUNDLE="$REPO_ROOT/.build/$APP_NAME.app"
STAMP="$REPO_ROOT/.build/PixPin.bundle-stamp"
# 打包逻辑变了就加一，让旧 stamp 失效一次。
PACKAGER_VERSION="4"
VENDOR_LIB="$REPO_ROOT/Vendor/onnxruntime/lib"
ENTITLEMENTS="$REPO_ROOT/App/PixPin.entitlements"
INFO_PLIST="$REPO_ROOT/App/Info.plist"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }

sha256_file() {
  shasum -a 256 "$1" | awk '{print $1}'
}

stamp_field() {
  [[ -f "$STAMP" ]] || return 1
  awk -F= -v k="$1" '$1==k {print substr($0, length(k)+2); exit}' "$STAMP"
}

log_cdhash() {
  local hash
  hash="$(codesign -dvvv "$BUNDLE" 2>&1 | sed -n 's/^CDHash=//p' | head -n 1 || true)"
  if [[ -n "$hash" ]]; then
    log "CDHash=${hash}"
  fi
}

# Vendor 里的 dylib：优先无版本号的名字，否则认 libonnxruntime.<ver>.dylib。
ort_source_path() {
  [[ -d "$VENDOR_LIB" ]] || return 0
  if [[ -e "$VENDOR_LIB/libonnxruntime.dylib" ]]; then
    printf '%s\n' "$VENDOR_LIB/libonnxruntime.dylib"
    return 0
  fi
  local f
  for f in "$VENDOR_LIB"/libonnxruntime.*.dylib; do
    [[ -e "$f" ]] || continue
    printf '%s\n' "$f"
    return 0
  done
}

ort_stamp_value() {
  local src
  src="$(ort_source_path || true)"
  if [[ -n "$src" && -e "$src" ]]; then
    sha256_file "$src"
  else
    printf 'none'
  fi
}

# 已打进 bundle 的 ORT dylib（与 Vendor 源文件 hash 对比，防手工改动 Frameworks）。
bundled_ort_stamp_value() {
  local dylib="$BUNDLE/Contents/Frameworks/libonnxruntime.dylib"
  if [[ -f "$dylib" ]]; then
    sha256_file "$dylib"
  else
    printf 'none'
  fi
}

# 签名策略：debug 不加 Hardened Runtime，release 加。
codesign_runtime_args() {
  if [[ "$CONFIG" == "release" ]]; then
    printf '%s\n' --options runtime
  fi
}

stamp_config_value() {
  if [[ "$CONFIG" == "release" ]]; then
    printf 'release-hardened'
  else
    printf 'debug-adhoc'
  fi
}

sync_models_into_bundle() {
  local dest="$BUNDLE/Contents/Resources/Models"
  if [[ -d "$REPO_ROOT/Models" ]]; then
    mkdir -p "$dest"
    # 只同步权重，不动签名。
    if command -v rsync >/dev/null 2>&1; then
      rsync -a --delete "$REPO_ROOT/Models/" "$dest/"
    else
      rm -rf "$dest"
      mkdir -p "$dest"
      cp -R "$REPO_ROOT/Models/." "$dest/"
    fi
    return 0
  fi
  return 1
}

# 主程序、plist、entitlements、ORT 源与 stamp 一致，且 bundle 签得对。
signature_inputs_match_stamp() {
  [[ -f "$STAMP" ]] || return 1
  [[ -x "$BUNDLE/Contents/MacOS/$APP_NAME" ]] || return 1
  [[ "$(stamp_field packager || true)" == "$PACKAGER_VERSION" ]] || return 1
  [[ "$(stamp_field config || true)" == "$(stamp_config_value)" ]] || return 1
  [[ "$(stamp_field binary || true)" == "$(sha256_file "$BINARY")" ]] || return 1
  [[ "$(stamp_field plist || true)" == "$(sha256_file "$INFO_PLIST")" ]] || return 1
  [[ "$(stamp_field entitlements || true)" == "$(sha256_file "$ENTITLEMENTS")" ]] || return 1
  [[ "$(stamp_field ort || true)" == "$(ort_stamp_value)" ]] || return 1
  [[ "$(stamp_field bundled_ort || true)" == "$(bundled_ort_stamp_value)" ]] || return 1
}

bundle_signature_valid() {
  local bid ident dylib_id
  bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$BUNDLE/Contents/Info.plist" 2>/dev/null)" || return 1
  [[ "$bid" == "$BUNDLE_ID" ]] || return 1
  codesign --verify "$BUNDLE" 2>/dev/null || return 1
  ident="$(codesign -dv "$BUNDLE" 2>&1 | sed -n 's/^Identifier=//p' | head -n 1)"
  [[ "$ident" == "$BUNDLE_ID" ]] || return 1
  otool -l "$BUNDLE/Contents/MacOS/$APP_NAME" | grep -q '@executable_path/../Frameworks' || return 1
  if [[ "$CONFIG" == "release" ]]; then
    codesign -d --entitlements - "$BUNDLE" 2>&1 | grep -q 'disable-library-validation' || return 1
  fi
  if [[ -n "$(ort_source_path || true)" ]]; then
    [[ -f "$BUNDLE/Contents/Frameworks/libonnxruntime.dylib" ]] || return 1
    dylib_id="$(otool -D "$BUNDLE/Contents/Frameworks/libonnxruntime.dylib" | awk 'NR==2 { print }')"
    [[ "$dylib_id" == "@rpath/libonnxruntime.dylib" ]] || return 1
  fi
}

bundle_is_current() {
  signature_inputs_match_stamp || return 1
  bundle_signature_valid || return 1
}

write_stamp() {
  mkdir -p "$REPO_ROOT/.build"
  local tmp
  tmp="$(mktemp "$REPO_ROOT/.build/PixPin.bundle-stamp.XXXXXX")"
  {
    printf 'packager=%s\n' "$PACKAGER_VERSION"
    printf 'config=%s\n' "$(stamp_config_value)"
    printf 'binary=%s\n' "$(sha256_file "$BINARY")"
    printf 'plist=%s\n' "$(sha256_file "$INFO_PLIST")"
    printf 'entitlements=%s\n' "$(sha256_file "$ENTITLEMENTS")"
    printf 'ort=%s\n' "$(ort_stamp_value)"
    printf 'bundled_ort=%s\n' "$(bundled_ort_stamp_value)"
    printf 'identifier=%s\n' "$BUNDLE_ID"
  } > "$tmp"
  mv "$tmp" "$STAMP"
}

# --- 1. 找到要打包的二进制 --------------------------------------------------
mkdir -p "$REPO_ROOT/.build"
if [[ -n "$BINARY_OVERRIDE" ]]; then
  if [[ "$BINARY_OVERRIDE" != /* ]]; then
    BINARY_OVERRIDE="$CALLER_PWD/$BINARY_OVERRIDE"
  fi
  BINARY="$(cd "$(dirname "$BINARY_OVERRIDE")" && pwd -P)/$(basename "$BINARY_OVERRIDE")"
else
  log "swift build -c $CONFIG"
  swift build -c "$CONFIG"
  BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"
  BINARY="$BIN_DIR/$APP_NAME"
fi
[[ -x "$BINARY" ]] || { echo "找不到可执行文件：$BINARY" >&2; exit 1; }

# 已经是产物本身就别 cp 覆盖自己。
if [[ "$BINARY" == "$BUNDLE/Contents/MacOS/$APP_NAME" ]]; then
  log "已是打包后的可执行文件：$BINARY"
  exit 0
fi

if bundle_is_current; then
  if sync_models_into_bundle; then
    log "签名输入未变，仅同步 Models/ → Resources/Models/"
  else
    log "二进制与签名输入未变，沿用已签名的 $BUNDLE"
  fi
  log_cdhash
  exit 0
fi

# --- 2. 组装 bundle ---------------------------------------------------------
runtime_label="无 Hardened Runtime"
[[ "$CONFIG" == "release" ]] && runtime_label="Hardened Runtime"
log "组装 ${BUNDLE} (${CONFIG}, ${runtime_label})"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" \
         "$BUNDLE/Contents/Resources/Models" \
         "$BUNDLE/Contents/Frameworks"

cp "$INFO_PLIST" "$BUNDLE/Contents/Info.plist"
bid="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$BUNDLE/Contents/Info.plist")"
[[ "$bid" == "$BUNDLE_ID" ]] || { echo "CFBundleIdentifier 必须是 ${BUNDLE_ID}，当前是 ${bid}" >&2; exit 1; }

cp "$BINARY" "$BUNDLE/Contents/MacOS/$APP_NAME"
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"

sync_models_into_bundle || warn "Models/ 不存在，打出来的 .app 里没有权重，启动后识别功能不可用。"

# --- 3. ONNX Runtime dylib --------------------------------------------------
# 无版本号和 libonnxruntime.<ver>.dylib 都认。只有带版本号的文件时，做符号链接。
ort_sources=()
if [[ -d "$VENDOR_LIB" ]]; then
  for f in "$VENDOR_LIB"/libonnxruntime*.dylib; do
    [[ -e "$f" ]] || continue
    ort_sources+=("$f")
  done
fi
if (( ${#ort_sources[@]} )); then
  log "拷贝 ONNX Runtime → Contents/Frameworks/"
  for f in "${ort_sources[@]}"; do
    # 跟随软链接，把真实文件拷进去。
    cp -L "$f" "$BUNDLE/Contents/Frameworks/$(basename "$f")"
  done
  pushd "$BUNDLE/Contents/Frameworks" >/dev/null
  if [[ ! -e libonnxruntime.dylib ]]; then
    for versioned in libonnxruntime.*.dylib; do
      [[ -e "$versioned" ]] || continue
      ln -sf "$versioned" libonnxruntime.dylib
      break
    done
  fi
  # install_name 改成 @rpath 形式，配合下面给主程序加的 LC_RPATH。
  # 符号链接时 install_name_tool / codesign 会改到真实文件上。
  if [[ -f libonnxruntime.dylib ]]; then
    dylib_sign_args=(--force --sign - --timestamp=none)
    while IFS= read -r arg; do
      [[ -n "$arg" ]] && dylib_sign_args+=("$arg")
    done < <(codesign_runtime_args)
    codesign --remove-signature libonnxruntime.dylib 2>/dev/null || true
    install_name_tool -id "@rpath/libonnxruntime.dylib" libonnxruntime.dylib
    codesign "${dylib_sign_args[@]}" libonnxruntime.dylib
  else
    warn "Vendor 里有 dylib，但没有拷进 Frameworks。"
  fi
  popd >/dev/null
else
  warn "Vendor/onnxruntime 里没有 libonnxruntime*.dylib，先跑 Scripts/fetch_onnxruntime.sh。"
  warn "没有 dylib 的 .app 照样能启动与定格，只是 ORTRuntime 会抛 runtimeUnavailable。"
fi

# --- 4. rpath ---------------------------------------------------------------
# 可执行文件在 Contents/MacOS/，dylib 在 Contents/Frameworks/。
# Xcode 产物通常已经签过名，不先去掉签名的话 install_name_tool 会失败。
log "修正 rpath"
codesign --remove-signature "$BUNDLE/Contents/MacOS/$APP_NAME" 2>/dev/null || true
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

# 隔离属性会让系统把 .app 转移执行，TCC 身份对不上仓库里这份签名。
xattr -cr "$BUNDLE" 2>/dev/null || true

# --- 5. ad-hoc 签名 ---------------------------------------------------------
# identifier 必须和 Info.plist 的 CFBundleIdentifier 一样，并且只在输入变化时重签。
# release 开 Hardened Runtime + disable-library-validation，才能 dlopen 第三方 ORT dylib。
# debug 不加 runtime，减轻开发时 TCC 与 cdhash 来回失效；仍嵌入 entitlements 供 release 一致。
# 由内向外签：先主程序（带 entitlements），再封 bundle，不用 --deep 去改 dylib。
# 不要为了过 TCC 打开 App Sandbox。
log "ad-hoc 签名 identifier=${BUNDLE_ID}"
[[ -f "$ENTITLEMENTS" ]] || { echo "找不到 $ENTITLEMENTS" >&2; exit 1; }

app_sign_args=(--force --sign - --timestamp=none --entitlements "$ENTITLEMENTS" --identifier "$BUNDLE_ID")
bundle_sign_args=(--force --sign - --timestamp=none --entitlements "$ENTITLEMENTS" --identifier "$BUNDLE_ID")
while IFS= read -r arg; do
  [[ -n "$arg" ]] && app_sign_args+=("$arg") && bundle_sign_args+=("$arg")
done < <(codesign_runtime_args)

codesign "${app_sign_args[@]}" "$BUNDLE/Contents/MacOS/$APP_NAME"
codesign "${bundle_sign_args[@]}" "$BUNDLE"
codesign --verify --verbose=2 "$BUNDLE"
ident="$(codesign -dv "$BUNDLE" 2>&1 | sed -n 's/^Identifier=//p' | head -n 1)"
[[ "$ident" == "$BUNDLE_ID" ]] || { echo "签名 identifier 不是 ${BUNDLE_ID}，实际 ${ident}" >&2; exit 1; }
write_stamp
log_cdhash

log "完成：$BUNDLE"
if [[ -z "$BINARY_OVERRIDE" ]]; then
  printf '\n运行：open %q\n' "$BUNDLE"
  printf '首次运行需要在「系统设置 → 隐私与安全性 → 屏幕录制」里勾选 PixPin。\n'
  printf '开发时若勾选仍失败，执行 Scripts/reset_screen_capture.sh 后再 Run。\n'
fi